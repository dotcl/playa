// Mixer.cs — a custom, Windows-only audio mixer.
//
// Background: the Windows libvlc output (mmdevice) shares a single audio session across the whole process,
// so MediaPlayer.Volume / Mute become process-wide globals and we cannot get independent volume per pane.
// To work around this, we steal each MediaPlayer's PCM via SetAudioCallbacks, apply per-pane volume, sum
// the results, and feed a single output (NAudio/WASAPI). The Lisp side just calls Register / SetGain.
//
// Buffering and mixing are left to NAudio's standard components (a hand-rolled ring buffer broke up
// the audio on underrun):
//   BufferedWaveProvider (one per pane, AddSamples from the callback)
//   → ToSampleProvider → LowCut / Denoiser (RNNoise) → Compressor (all per-pane, off by default)
//   → VolumeSampleProvider (per-pane volume)
//   → MixingSampleProvider (sum) → WasapiOut.
// The output matches the device's real sample rate and we make libvlc emit at the same rate (to avoid
// resampling / pitch drift).
//
// Other OSes (mac/Linux) support per-stream volume natively, so this mixer is not used there.
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using LibVLCSharp.Shared;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;
using NAudio.CoreAudioApi;

namespace Playa;

public sealed class Mixer
{
    const int Channels = 2;
    int _rate;
    WasapiOut _output = null!;
    MixingSampleProvider _mixer = null!;
    readonly object _lock = new();
    readonly List<Source> _srcs = new();

    static Mixer? _instance;
    public static Mixer Instance => _instance ??= new Mixer();

    sealed class Source
    {
        public BufferedWaveProvider Buffer = null!;
        public LowCut LowCut = null!;
        public Denoiser Denoiser = null!;
        public Compressor Compressor = null!;
        public VolumeSampleProvider Volume = null!;
        // Held to keep the delegates from being garbage collected.
        public MediaPlayer.LibVLCAudioPlayCb PlayCb = null!;
        public MediaPlayer.LibVLCAudioFlushCb FlushCb = null!;
        public byte[] Scratch = Array.Empty<byte>();
    }

    Mixer()
    {
        // Match the sample rate of the default output device's mix format.
        using (var en = new MMDeviceEnumerator())
        {
            var dev = en.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
            _rate = dev.AudioClient.MixFormat.SampleRate;
        }
        _mixer = new MixingSampleProvider(WaveFormat.CreateIeeeFloatWaveFormat(_rate, Channels))
        {
            ReadFully = true   // Keep returning silence even when the input is empty so the device doesn't stop
        };
        _output = new WasapiOut(AudioClientShareMode.Shared, 100);
        _output.Init(_mixer);
        _output.Play();
    }

    // Static API called from Lisp (delegates to the instance).
    public static int Register(MediaPlayer mp) => Instance.DoRegister(mp);
    public static void SetGain(int id, float gain) => Instance.DoSetGain(id, gain);
    public static void SetCompress(int id, bool on) => Instance.DoSetCompress(id, on);
    // Noise mode: 0 off, 1 low cut (120 Hz high-pass), 2 RNNoise (with some of the original mixed back).
    public static void SetDenoise(int id, int mode) => Instance.DoSetDenoise(id, mode);
    // rnnoise.dll loads and the device runs at 48 kHz (what RNNoise needs).
    public static bool DenoiseAvailable => Instance._rate == 48000 && Denoiser.LibraryAvailable;
    // [input peak dB, output peak dB, applied gain dB, noise-stage reduction dB, voice probability]
    // of the pane's compressor and denoiser, for its meter.
    public static float[] Meter(int id) => Instance.DoMeter(id);

    // Register a MediaPlayer: steal its audio into the callback as device-rate S16N/stereo and route it
    // into this pane's buffer. Returns the source id (used by SetGain). Must be called before Play.
    int DoRegister(MediaPlayer mp)
    {
        var src = new Source();
        src.Buffer = new BufferedWaveProvider(new WaveFormat(_rate, 16, Channels))
        {
            DiscardOnBufferOverflow = true,
            BufferDuration = TimeSpan.FromSeconds(2)
        };
        src.LowCut = new LowCut(src.Buffer.ToSampleProvider());
        src.Denoiser = new Denoiser(src.LowCut);
        src.Compressor = new Compressor(src.Denoiser);
        src.Volume = new VolumeSampleProvider(src.Compressor) { Volume = 1f };
        src.PlayCb = (data, samples, count, pts) =>
        {
            int bytes = (int)count * Channels * 2; // S16 stereo
            if (src.Scratch.Length < bytes) src.Scratch = new byte[bytes];
            Marshal.Copy(samples, src.Scratch, 0, bytes);
            src.Buffer.AddSamples(src.Scratch, 0, bytes);
        };
        src.FlushCb = (data, pts) => src.Buffer.ClearBuffer();
        mp.SetAudioFormat("S16N", (uint)_rate, Channels);
        mp.SetAudioCallbacks(src.PlayCb, null, null, src.FlushCb, null);
        lock (_lock)
        {
            _mixer.AddMixerInput(src.Volume);
            _srcs.Add(src);
            return _srcs.Count - 1;
        }
    }

    void DoSetGain(int id, float gain)
    {
        lock (_lock) { if (id >= 0 && id < _srcs.Count) _srcs[id].Volume.Volume = gain; }
    }

    void DoSetCompress(int id, bool on)
    {
        lock (_lock) { if (id >= 0 && id < _srcs.Count) _srcs[id].Compressor.Enabled = on; }
    }

    void DoSetDenoise(int id, int mode)
    {
        lock (_lock)
        {
            if (id < 0 || id >= _srcs.Count) return;
            _srcs[id].LowCut.Enabled = mode == 1;
            _srcs[id].Denoiser.Enabled = mode == 2;
        }
    }

    float[] DoMeter(int id)
    {
        lock (_lock)
        {
            if (id < 0 || id >= _srcs.Count) return new float[] { -96f, -96f, 0f, 0f, 0f };
            var c = _srcs[id].Compressor; var d = _srcs[id].Denoiser; var l = _srcs[id].LowCut;
            float nr = d.Enabled ? d.ReductionDb : l.Enabled ? l.ReductionDb : 0f;
            return new float[] { c.InPeakDb, c.OutPeakDb, c.GainDb, nr, d.VoiceProb };
        }
    }
}
