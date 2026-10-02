// LowCut.cs — per-pane high-pass filter for Mixer (Windows only).
//
// Car interiors, air conditioning and handling noise sit mostly below the voice. Two cascaded
// 2nd-order Butterworth high-passes at 120 Hz (24 dB/octave) take that away without judging what
// is speech, so nothing else goes quiet — unlike RNNoise, which mutes whatever it does not call
// a voice. Bypassed unless Enabled.
using System;
using NAudio.Dsp;
using NAudio.Wave;

namespace Playa;

public sealed class LowCut : ISampleProvider
{
    const float Cutoff = 120f, Q = 0.7071f;
    readonly ISampleProvider _src;
    readonly int _channels;
    readonly BiQuadFilter[] _a, _b;   // two stages per channel

    public volatile bool Enabled;
    /// <summary>Output vs input level of the last block, dB (<= 0): what the filter took away.</summary>
    public volatile float ReductionDb = 0f;

    public LowCut(ISampleProvider src)
    {
        _src = src;
        _channels = src.WaveFormat.Channels;
        int rate = src.WaveFormat.SampleRate;
        _a = new BiQuadFilter[_channels];
        _b = new BiQuadFilter[_channels];
        for (int c = 0; c < _channels; c++)
        {
            _a[c] = BiQuadFilter.HighPassFilter(rate, Cutoff, Q);
            _b[c] = BiQuadFilter.HighPassFilter(rate, Cutoff, Q);
        }
    }

    public WaveFormat WaveFormat => _src.WaveFormat;

    public int Read(float[] buffer, int offset, int count)
    {
        int n = _src.Read(buffer, offset, count);
        if (!Enabled || n == 0) return n;
        double inPow = 0, outPow = 0;
        for (int i = 0; i < n; i++)
        {
            int c = i % _channels;
            float x = buffer[offset + i];
            float y = _b[c].Transform(_a[c].Transform(x));
            inPow += x * x; outPow += y * y;
            buffer[offset + i] = y;
        }
        ReductionDb = inPow > 1e-12 ? (float)(10 * Math.Log10(Math.Max(outPow, 1e-12) / inPow)) : 0f;
        return n;
    }
}
