// Denoiser.cs — per-pane noise suppression for Mixer with RNNoise (Windows only).
//
// Amateur footage carries a steady background (car interiors, air conditioning, hiss). RNNoise
// (Xiph, a small recurrent network) removes what is not speech, frame by frame: 480 samples of
// 48 kHz mono, as float in the 16-bit range. Each channel gets its own state. Samples go through a
// FIFO so Read can hand back exactly what was asked for; the cost is one frame (10 ms) of delay.
// rnnoise.dll is optional: if it is missing (no build for this architecture) or the device does
// not run at 48 kHz, Available is false and the stage passes audio through untouched.
using System;
using System.Runtime.InteropServices;
using NAudio.Wave;

namespace Playa;

public sealed unsafe class Denoiser : ISampleProvider, IDisposable
{
    const int Frame = 480;   // RNNoise works on 10 ms of 48 kHz audio
    const float Scale = 32768f;

    [DllImport("rnnoise", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr rnnoise_create(IntPtr model);
    [DllImport("rnnoise", CallingConvention = CallingConvention.Cdecl)]
    static extern void rnnoise_destroy(IntPtr st);
    [DllImport("rnnoise", CallingConvention = CallingConvention.Cdecl)]
    static extern float rnnoise_process_frame(IntPtr st, float* output, float* input);

    static bool? _libOk;
    /// <summary>rnnoise.dll loads (checked once).</summary>
    public static bool LibraryAvailable
    {
        get
        {
            if (_libOk is null)
            {
                try { var st = rnnoise_create(IntPtr.Zero); rnnoise_destroy(st); _libOk = true; }
                catch (Exception) { _libOk = false; }   // DllNotFoundException, BadImageFormatException
            }
            return _libOk.Value;
        }
    }

    readonly ISampleProvider _src;
    readonly int _channels;
    readonly IntPtr[] _states = Array.Empty<IntPtr>();
    readonly float[][] _inBuf, _outBuf;   // per channel: pending input, processed output (FIFOs)
    readonly float[][] _dryBuf;            // per channel: the original, delayed to line up with the output
    readonly int[] _inLen, _outLen, _dryLen;
    readonly float[] _frameIn = new float[Frame], _frameOut = new float[Frame];

    public bool Available { get; }
    public volatile bool Enabled;
    /// <summary>Share of the original mixed back in (0..1). RNNoise alone mutes everything it does not
    /// call speech (moans, movement); 0.25 caps the reduction near -12 dB so those stay audible.</summary>
    public volatile float DryMix = 0.25f;

    // Meter readings of the last block: how much was removed (output vs input level, dB, <= 0)
    // and RNNoise's speech probability (0..1, mean over the block's frames).
    public volatile float ReductionDb = 0f, VoiceProb = 0f;

    public Denoiser(ISampleProvider src)
    {
        _src = src;
        _channels = src.WaveFormat.Channels;
        _inBuf = new float[_channels][]; _outBuf = new float[_channels][]; _dryBuf = new float[_channels][];
        _inLen = new int[_channels]; _outLen = new int[_channels]; _dryLen = new int[_channels];
        Available = src.WaveFormat.SampleRate == 48000 && LibraryAvailable;
        if (!Available) return;
        _states = new IntPtr[_channels];
        for (int c = 0; c < _channels; c++)
        {
            _states[c] = rnnoise_create(IntPtr.Zero);
            _inBuf[c] = new float[Frame * 64];
            _outBuf[c] = new float[Frame * 64];
            _dryBuf[c] = new float[Frame * 64];
            // Prime the output (and the dry copy, to stay in step) with one silent frame so a Read
            // never finds it short.
            _outLen[c] = Frame;
            _dryLen[c] = Frame;
        }
    }

    public WaveFormat WaveFormat => _src.WaveFormat;

    public int Read(float[] buffer, int offset, int count)
    {
        int n = _src.Read(buffer, offset, count);
        if (!Available || !Enabled || n == 0) return n;

        int frames = n / _channels;
        double inPow = 0, outPow = 0, voice = 0; int voiceFrames = 0;
        for (int c = 0; c < _channels; c++)
        {
            // Append this channel's samples to its input FIFO (grow if a caller asks for a lot), and
            // keep the original in the dry FIFO, which runs one frame behind like the output.
            Ensure(ref _inBuf[c], _inLen[c] + frames);
            Ensure(ref _dryBuf[c], _dryLen[c] + frames);
            for (int i = 0; i < frames; i++)
            {
                float x = buffer[offset + i * _channels + c];
                inPow += x * x;
                _inBuf[c][_inLen[c] + i] = x * Scale;
                _dryBuf[c][_dryLen[c] + i] = x;
            }
            _inLen[c] += frames;
            _dryLen[c] += frames;

            // Run every complete frame through RNNoise into the output FIFO.
            int pos = 0;
            while (_inLen[c] - pos >= Frame)
            {
                Array.Copy(_inBuf[c], pos, _frameIn, 0, Frame);
                float p;
                fixed (float* fi = _frameIn, fo = _frameOut)
                    p = rnnoise_process_frame(_states[c], fo, fi);
                voice += p; voiceFrames++;
                Ensure(ref _outBuf[c], _outLen[c] + Frame);
                Array.Copy(_frameOut, 0, _outBuf[c], _outLen[c], Frame);
                _outLen[c] += Frame;
                pos += Frame;
            }
            if (pos > 0)
            {
                Array.Copy(_inBuf[c], pos, _inBuf[c], 0, _inLen[c] - pos);
                _inLen[c] -= pos;
            }

            // Hand back the oldest processed samples, with DryMix of the original blended back.
            float mix = Math.Clamp(DryMix, 0f, 1f);
            int take = Math.Min(frames, Math.Min(_outLen[c], _dryLen[c]));
            for (int i = 0; i < take; i++)
            {
                float y = (1f - mix) * (_outBuf[c][i] / Scale) + mix * _dryBuf[c][i];
                outPow += y * y;
                buffer[offset + i * _channels + c] = y;
            }
            for (int i = take; i < frames; i++) buffer[offset + i * _channels + c] = 0f;
            Array.Copy(_outBuf[c], take, _outBuf[c], 0, _outLen[c] - take);
            _outLen[c] -= take;
            Array.Copy(_dryBuf[c], take, _dryBuf[c], 0, _dryLen[c] - take);
            _dryLen[c] -= take;
        }
        ReductionDb = inPow > 1e-12 ? (float)(10 * Math.Log10(Math.Max(outPow, 1e-12) / inPow)) : 0f;
        if (voiceFrames > 0) VoiceProb = (float)(voice / voiceFrames);
        return n;
    }

    static void Ensure(ref float[] buf, int size)
    {
        if (buf.Length < size) Array.Resize(ref buf, Math.Max(size, buf.Length * 2));
    }

    public void Dispose()
    {
        foreach (var st in _states) if (st != IntPtr.Zero) rnnoise_destroy(st);
    }
}
