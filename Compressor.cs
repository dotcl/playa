// Compressor.cs — a per-pane dynamics compressor for Mixer (Windows only).
//
// Amateur footage swings from a whisper to a shout and is often recorded far too low. This
// evens it out: a stereo-linked peak follower (fast attack, slow release) drives a 4:1
// compressor above -24 dBFS, makeup gain lifts the whole thing, and a final limiter keeps the
// sum under -1 dBFS so the lifted audio never clips. Bypassed unless Enabled.
using System;
using NAudio.Wave;

namespace Playa;

public sealed class Compressor : ISampleProvider
{
    readonly ISampleProvider _src;
    readonly int _channels;
    readonly float _attack, _release;   // per-sample smoothing coefficients
    float _env;                         // envelope (linear peak)

    public volatile bool Enabled;

    // Meter readings of the last block read (for the pane's meter): input and output peaks and the
    // gain applied (makeup included), in dB. Written by the audio thread, read by the UI.
    public volatile float InPeakDb = -96f, OutPeakDb = -96f, GainDb = 0f;
    public float ThresholdDb = -24f;
    public float Ratio = 4f;
    public float MakeupDb = 12f;
    public float CeilingDb = -1f;

    public Compressor(ISampleProvider src)
    {
        _src = src;
        _channels = src.WaveFormat.Channels;
        float rate = src.WaveFormat.SampleRate;
        _attack = (float)Math.Exp(-1.0 / (0.005 * rate));   // 5 ms
        _release = (float)Math.Exp(-1.0 / (0.250 * rate));  // 250 ms
    }

    public WaveFormat WaveFormat => _src.WaveFormat;

    static float DbToLin(float db) => (float)Math.Pow(10.0, db / 20.0);
    static float LinToDb(float lin) => 20f * (float)Math.Log10(Math.Max(lin, 1e-9f));

    public int Read(float[] buffer, int offset, int count)
    {
        int n = _src.Read(buffer, offset, count);
        if (n == 0) return n;
        if (!Enabled)
        {
            // Bypassed: still measure, so the meter moves when only the denoiser is on.
            float p = 0f;
            for (int i = offset; i < offset + n; i++) p = Math.Max(p, Math.Abs(buffer[i]));
            InPeakDb = OutPeakDb = LinToDb(p);
            GainDb = 0f;
            return n;
        }

        float makeup = DbToLin(MakeupDb), ceiling = DbToLin(CeilingDb);
        float knee = 0.7f * ceiling, span = ceiling - knee;
        float inPeak = 0f, outPeak = 0f, gainSum = 0f; int frames = 0;
        for (int i = offset; i < offset + n; i += _channels)
        {
            // Stereo-linked: the louder channel sets the gain for all of them.
            float peak = 0f;
            for (int c = 0; c < _channels && i + c < offset + n; c++)
                peak = Math.Max(peak, Math.Abs(buffer[i + c]));
            float coef = peak > _env ? _attack : _release;
            _env = coef * _env + (1f - coef) * peak;

            float over = LinToDb(_env) - ThresholdDb;
            float gainDb = over > 0f ? -over * (1f - 1f / Ratio) : 0f;
            float gain = DbToLin(gainDb) * makeup;
            gainSum += gainDb + MakeupDb; frames++;
            inPeak = Math.Max(inPeak, peak);

            for (int c = 0; c < _channels && i + c < offset + n; c++)
            {
                float s = buffer[i + c] * gain;
                // Soft limiter: untouched below the knee (70% of the ceiling), then a tanh curve
                // that meets the knee with slope 1 and approaches the ceiling without reaching it.
                float a = Math.Abs(s);
                if (a > knee) s = Math.Sign(s) * (knee + span * (float)Math.Tanh((a - knee) / span));
                buffer[i + c] = s;
                outPeak = Math.Max(outPeak, Math.Abs(s));
            }
        }
        InPeakDb = LinToDb(inPeak);
        OutPeakDb = LinToDb(outPeak);
        if (frames > 0) GainDb = gainSum / frames;
        return n;
    }
}
