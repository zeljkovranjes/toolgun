// toolgun-unreal dump: every export of each listed package as JSON, the way
// FModel shows it (for looking into an asset the importer reads wrongly).
using Newtonsoft.Json;

namespace Toolgun.Unreal;

public static class Dump
{
    public static int Run(Source source, Options o)
    {
        if (o.Assets == null)
            throw new UserError("dump needs --assets LIST (one package path per line)");
        foreach (var path in File.ReadAllLines(o.Assets).Select(l => l.Trim()).Where(l => l != ""))
        {
            var target = Path.Combine(o.Out, Exporter.FileId(path) + ".json");
            Directory.CreateDirectory(Path.GetDirectoryName(target)!);
            try
            {
                var package = source.Provider.LoadPackage(path);
                var exports = new List<object>();
                foreach (var lazy in package.ExportsLazy)
                {
                    try
                    {
                        exports.Add(lazy.Value);
                    }
                    catch (Exception e)
                    {
                        exports.Add(new { Error = e.Message });
                    }
                }
                File.WriteAllText(target, JsonConvert.SerializeObject(exports, Formatting.Indented));
                Console.WriteLine(target);
            }
            catch (Exception e)
            {
                Console.Error.WriteLine($"{path}: {e.Message}");
            }
        }
        return 0;
    }
}
