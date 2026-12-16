namespace HumanoidMocap.Core;

// Compare warmed batches with the same number of images. A small lead can be timing noise.
internal sealed record ProviderSample(double Milliseconds, float[] Prediction)
{
    internal bool PreferOver(ProviderSample baseline)
    {
        if (!double.IsFinite(Milliseconds) || !double.IsFinite(baseline.Milliseconds) ||
            Milliseconds <= 0 || Milliseconds > baseline.Milliseconds * .95 ||
            Prediction.Length == 0 || Prediction.Length != baseline.Prediction.Length) return false;
        double energy = 0, error = 0;
        for (int i = 0; i < Prediction.Length; i++)
        {
            double expected = baseline.Prediction[i];
            double delta = Prediction[i] - expected;
            energy += expected * expected;
            error += delta * delta;
        }
        // Require a meaningful reference and at most 1% relative L2 error.
        return double.IsFinite(energy) && energy > 0 && error <= .0001 * energy;
    }
}
