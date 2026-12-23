using System.Text.Json;
using UAssetAPI;
using UAssetAPI.ExportTypes;
using UAssetAPI.PropertyTypes.Objects;
using UAssetAPI.UnrealTypes;
using UAssetAPI.Unversioned;

var map = new Usmap(args[0]);
var asset = new UAsset(args[1], EngineVersion.VER_UE5_3, map);
if (!asset.HasUnversionedProperties)
    throw new InvalidDataException("Expected unversioned properties");

var exports = asset.Exports.ToLookup(e => e.ObjectName.ToString());
var result = new Dictionary<string, object>();
foreach (var (name, fields) in JsonSerializer.Deserialize<Dictionary<string, string[]>>(args[2]))
{
    var export = exports[name].Single() as NormalExport
        ?? throw new InvalidDataException($"Unreadable export {name}");
    var requested = fields.ToHashSet();
    var names = export.Data.Select(p => p.Name.ToString()).Concat(requested).ToHashSet();
    var root = export.GetClassTypeForAncestry(asset, out var module);
    var ancestry = new AncestryInfo();
    ancestry.SetAsParent(root, module);
    var chain = new List<object>();
    var visited = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
    var slots = new List<object>();
    var offset = 0;
    for (var type = root.ToString(); !string.IsNullOrEmpty(type);)
    {
        var schema = map.GetSchemaFromName(type, asset);
        if (!visited.Add(schema.Name))
            throw new InvalidDataException($"Cyclic schema at {type}");
        chain.Add(new { name = schema.Name, module = schema.ModulePath, count = schema.PropCount });
        foreach (var (index, field) in schema.Properties.OrderBy(kv => kv.Key))
        {
            if (index != field.SchemaIndex || index >= schema.PropCount || field.ArrayIndex >= field.ArraySize)
                throw new InvalidDataException($"Invalid slot for {type}.{field.Name}");
            if (!names.Contains(field.Name))
                continue;
            var key = FName.DefineDummy(asset, field.Name);
            // UAssetGUI's zero mask follows GenerateUnversionedHeader's slot order
            if (!map.TryGetProperty<UsmapProperty>(key, ancestry, field.ArrayIndex, asset, out _, out int slot)
                || slot != offset + index)
                throw new InvalidDataException($"Ambiguous slot for {type}.{field.Name}");
            string kind = field.PropertyData.Type.ToString();
            PropertyData prototype = kind switch
            {
                "FloatProperty" => new FloatPropertyData(key),
                "BoolProperty" => new BoolPropertyData(key),
                _ => null
            };
            slots.Add(new
            {
                name = field.Name,
                owner = schema.Name,
                kind,
                slot,
                index,
                dimension = field.ArraySize,
                element = field.ArrayIndex,
                flags = field.PropertyFlags.ToString(),
                prototype = prototype == null ? null : asset.SerializeJsonObject(prototype)
            });
        }
        offset += schema.PropCount;
        type = schema.SuperType;
    }
    var scalars = export.Data.Where(p => requested.Contains(p.Name.ToString())).Select(p => new
    {
        name = p.Name.ToString(),
        index = p.ArrayIndex,
        zero = p.IsZero,
        value = p switch
        {
            FloatPropertyData f => (object)(double)f.Value,
            BoolPropertyData b => b.Value,
            _ => throw new InvalidDataException($"Unsupported {name}.{p.Name}")
        }
    });
    result.Add(name, new { chain, slots, scalars });
}
File.WriteAllText(args[3], JsonSerializer.Serialize(result));
