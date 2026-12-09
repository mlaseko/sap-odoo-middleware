using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Mvc;
using SapOdooMiddleware.Persistence;

namespace SapOdooMiddleware.Controllers;

/// <summary>
/// Public product pictures stored in Parts_Catalog (catalogue_media.oitm_image_file), for parts whose
/// picture has no other home: e.g. the VIKA/DPA/Borsehung brand pictures, whose own storage refuses
/// other sites. oitm.image_url points here, so the pictures show in Data-Sync-Hub and the mobile app.
///
/// Outside /api, so no API key is needed: an image tag can't send one. The path starts with /autohub,
/// so the request resolves to the Autohub tenant (Parts_Catalog). A stored picture never changes,
/// so responses are cached for a year (Cloudflare and browsers).
/// </summary>
[ApiController]
[Route("autohub/catalogue-images")]
public sealed partial class CatalogueImagesController : ControllerBase
{
    private const string CacheForever = "public, max-age=31536000, immutable";

    private readonly ICatalogueImageRepository _images;
    public CatalogueImagesController(ICatalogueImageRepository images) => _images = images;

    /// <summary>
    /// GET /autohub/catalogue-images/{id}.jpg (also .jpeg, .png, .webp, or the bare id).
    /// 200 with the picture; 304 when the client already has it (If-None-Match); 404 when unknown.
    /// </summary>
    [HttpGet("{file}")]
    [ProducesResponseType(StatusCodes.Status200OK)]
    [ProducesResponseType(StatusCodes.Status304NotModified)]
    [ProducesResponseType(StatusCodes.Status404NotFound)]
    public async Task<IActionResult> Get(string file, CancellationToken ct)
    {
        if (ParseId(file) is not { } id) return NotFound();

        var image = await _images.GetAsync(id, ct);
        if (image is null) return NotFound();

        var etag = $"\"{image.Sha1}\"";
        Response.Headers.CacheControl = CacheForever;
        Response.Headers.ETag = etag;
        Response.Headers.XContentTypeOptions = "nosniff";
        if (Request.Headers.IfNoneMatch.Any(v => v == etag || v == "*"))
            return StatusCode(StatusCodes.Status304NotModified);

        return File(image.Bytes, image.ContentType);
    }

    /// <summary>The picture id in "123", "123.jpg", "123.jpeg", "123.png" or "123.webp"; null for anything else.</summary>
    public static long? ParseId(string? file)
    {
        var m = FileName().Match(file ?? string.Empty);
        return m.Success && long.TryParse(m.Groups[1].Value, out var id) && id > 0 ? id : null;
    }

    [GeneratedRegex(@"^([0-9]{1,18})(\.(jpe?g|png|webp))?$", RegexOptions.IgnoreCase)]
    private static partial Regex FileName();
}
