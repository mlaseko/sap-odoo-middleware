using Npgsql;
using SapOdooMiddleware.Configuration;

namespace SapOdooMiddleware.Persistence;

/// <summary>One stored product picture: its bytes, type and SHA-1 (used as the ETag).</summary>
public sealed record CatalogueImage(string ContentType, byte[] Bytes, string Sha1);

public interface ICatalogueImageRepository
{
    /// <summary>The picture with this id, or null when there is none.</summary>
    Task<CatalogueImage?> GetAsync(long id, CancellationToken ct);
}

/// <summary>
/// Autohub Neon (Parts_Catalog): product pictures kept in the database, for parts whose picture has no
/// other home. Table from migrations/2026-12-09__oitm_image_file.sql. Rows never change.
/// </summary>
public sealed class CatalogueImageRepository : ICatalogueImageRepository
{
    private readonly ICompanyContext _company;
    public CatalogueImageRepository(ICompanyContext company) => _company = company;

    public async Task<CatalogueImage?> GetAsync(long id, CancellationToken ct)
    {
        await using var conn = new NpgsqlConnection(_company.Current.Neon.ConnectionString);
        await conn.OpenAsync(ct);
        await using var cmd = new NpgsqlCommand(
            "SELECT content_type, image, sha1 FROM catalogue_media.oitm_image_file WHERE id = @id", conn);
        cmd.Parameters.AddWithValue("id", id);
        await using var r = await cmd.ExecuteReaderAsync(ct);
        if (!await r.ReadAsync(ct)) return null;
        return new CatalogueImage(r.GetString(0), (byte[])r[1], r.GetString(2).Trim());
    }
}
