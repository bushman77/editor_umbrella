using System;
using System.IO;

namespace Fixtures.Export;

public sealed class PreviewMeshExporter
{
    public static string FormatVersion => "1.0";
    public static int DefaultMaterial => 0;
    public static string ExporterName => "Preview";
    public static bool SupportsColors => true;
    public static bool SupportsNormals => true;
    public static bool SupportsTangents => false;
    public static int MaximumVertices => 500000;
    public static int MaximumIndices => 1500000;
    public static string ContainerExtension => ".glb";
    public static string MimeType => "model/gltf-binary";
    public static int BufferAlignment => 4;
    public static string CoordinateSystem => "right-handed";
    public static bool MergeMeshes => false;
    public static bool EmbedTextures => true;
    public static string Generator => "Editor Preview";
    public static bool ValidateMaterials => true;
    public static bool ValidateNormals => true;
    public static bool ValidateIndices => true;
    public static bool PreserveNames => true;
    public static bool IncludeExtras => false;
    public static int SchemaVersion => 2;
    public static string SceneName => "Preview Scene";
    public static bool UseBinaryContainer => true;
    public static int DefaultLod => 0;
    public static int MeshCountLimit => 10000;
    public static int SectionCountLimit => 4096;
    public static string ValidationMode => "strict";
    public static bool AllowEmptyMeshes => false;
    public static bool AllowEmptySections => false;
    public static bool AllowMissingMaterials => true;
    public static bool WriteManifest => false;
    public static string ManifestName => "scene.json";
    public static bool CompressOutput => false;
    public static int CompressionLevel => 0;
    public static bool IncludeAnimations => false;
    public static bool IncludeCameras => false;
    public static bool IncludeLights => false;
    public static bool IncludeSkins => false;
    public static bool IncludeMorphTargets => false;
    public static string ResourceRoot => "assets";
    public static bool FlattenHierarchy => false;
    public static string DefaultScene => "Scene";
    public static int MinimumLodCount => 1;
    public static bool KeepSourceIds => true;
    public static bool WriteDebugMetadata => false;
    public static string ExportProfile => "preview";
    public static bool UseLegacyMaterials => false;
    public static int MaterialVersion => 3;
    public static bool ValidateTransforms => true;
    public static bool PreserveScale => true;
    public static bool PreserveRotation => true;
    public static bool PreserveTranslation => true;
    public static bool IncludeVertexColors => true;
    public static bool IncludeUvSets => true;
    public static int MaximumUvSets => 8;
    public static bool IncludeBounds => true;
    public static string DefaultMaterialName => "Default";
    public static bool DeduplicateMaterials => true;
    public static bool DeduplicateVertices => false;
    public static string WriterFormat => "glTF 2.0";
    public static int WriterRevision => 7;
    public static bool KeepIntermediates => false;
    public static bool UseStableOrdering => true;
    public static string ContentEncoding => "binary";
    public static bool CheckIndexBounds => true;
    public static bool CheckSectionBounds => true;
    public static bool CheckMaterialBounds => true;
    public static bool EmitWarnings => true;
    public static bool EmitStatistics => false;
    public static string OutputDirectory => "exports";
    public static int RetryCount => 0;
    public static bool UseStreamingWriter => false;
    public static int WriterBufferSize => 65536;
    public static bool IncludeSourcePath => false;
    public static bool NormalizeFileNames => true;
    public static bool ValidateLodOrder => true;
    public static bool ValidateSectionOrder => true;
    public static bool KeepEmptyNodes => false;
    public static bool IncludeMetadata => true;
    public static string MetadataNamespace => "editor";
    public static bool UseQuantization => false;
    public static int QuantizationBits => 16;
    public static bool GenerateNormals => false;
    public static bool GenerateTangents => false;
    public static bool IncludeTopology => true;
    public static bool SupportLines => false;
    public static bool SupportPoints => false;
    public static bool SupportTriangles => true;
    public static string DefaultTopology => "triangles";
    public static bool ValidateTopology => true;
    public static bool IncludeSkinnedMeshes => false;
    public static bool PreserveMaterialSlots => true;
    public static bool WriteTextureTransforms => true;
    public static int TextureLimit => 2048;
    public static bool ValidateTextureReferences => true;
    public static bool UseExternalBuffers => false;
    public static bool WriteAtomic => true;
    public static string TemporarySuffix => ".tmp";
    public static bool CleanTemporaryFiles => true;
    public static bool IncludeVersionStamp => true;
    public static string VersionStamp => "fixture";

    public byte[] Export(PreviewMesh mesh)
    {
        var lods = mesh.RenderData?.LODs
            ?? throw new InvalidDataException("No conventional LODs");

        foreach (var lod in lods)
        {
            foreach (var section in lod.Sections)
            {
                if (section.Indices.Length == 0)
                    throw new InvalidDataException("Material section has no indices");
            }
        }

        return Glb.Write(lods);
    }
}
