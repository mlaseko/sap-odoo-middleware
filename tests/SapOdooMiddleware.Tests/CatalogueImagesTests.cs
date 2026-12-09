using System.Net;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.DependencyInjection;
using Moq;
using SapOdooMiddleware.Controllers;
using SapOdooMiddleware.Persistence;
using SapOdooMiddleware.Services;

namespace SapOdooMiddleware.Tests;

public class CatalogueImagesTests : IClassFixture<CatalogueImagesTests.TestAppFactory>
{
    private static readonly byte[] Jpeg = { 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46 };
    private const string Sha1 = "0123456789abcdef0123456789abcdef01234567";

    private readonly HttpClient _client;
    public CatalogueImagesTests(TestAppFactory factory) => _client = factory.CreateClient();

    [Theory]
    [InlineData("42", 42L)]
    [InlineData("42.jpg", 42L)]
    [InlineData("42.JPEG", 42L)]
    [InlineData("42.png", 42L)]
    [InlineData("42.webp", 42L)]
    [InlineData("0", null)]
    [InlineData("42.gif", null)]
    [InlineData("42.jpg.exe", null)]
    [InlineData("-1", null)]
    [InlineData("abc", null)]
    [InlineData("", null)]
    [InlineData("1234567890123456789", null)]
    public void ParseId_AcceptsOnlyAnIdWithAPictureExtension(string file, long? expected)
    {
        Assert.Equal(expected, CatalogueImagesController.ParseId(file));
    }

    [Fact]
    public async Task Get_NoApiKey_ReturnsThePictureWithLongCache()
    {
        var response = await _client.GetAsync("/autohub/catalogue-images/7.jpg");

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal("image/jpeg", response.Content.Headers.ContentType?.MediaType);
        Assert.Equal(Jpeg, await response.Content.ReadAsByteArrayAsync());
        Assert.Contains("immutable", response.Headers.CacheControl?.ToString());
        Assert.Equal($"\"{Sha1}\"", response.Headers.ETag?.Tag);
    }

    [Fact]
    public async Task Get_MatchingETag_Returns304()
    {
        var request = new HttpRequestMessage(HttpMethod.Get, "/autohub/catalogue-images/7.jpg");
        request.Headers.TryAddWithoutValidation("If-None-Match", $"\"{Sha1}\"");

        var response = await _client.SendAsync(request);

        Assert.Equal(HttpStatusCode.NotModified, response.StatusCode);
    }

    [Fact]
    public async Task Get_UnknownId_Returns404()
    {
        var response = await _client.GetAsync("/autohub/catalogue-images/8.jpg");
        Assert.Equal(HttpStatusCode.NotFound, response.StatusCode);
    }

    [Fact]
    public async Task Get_BadFileName_Returns404()
    {
        var response = await _client.GetAsync("/autohub/catalogue-images/7.gif");
        Assert.Equal(HttpStatusCode.NotFound, response.StatusCode);
    }

    public class TestAppFactory : WebApplicationFactory<Program>
    {
        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseSetting("ApiKey:Key", "test-api-key");
            builder.UseSetting("SapB1:Server", "localhost");
            builder.UseSetting("Odoo:BaseUrl", "http://localhost");

            builder.ConfigureServices(services =>
            {
                services.AddSingleton(new Mock<ISapB1Service>().Object);
                services.AddSingleton<IOdooService>(new Mock<IOdooService>().Object);

                var images = new Mock<ICatalogueImageRepository>();
                images.Setup(r => r.GetAsync(7, It.IsAny<CancellationToken>()))
                      .ReturnsAsync(new CatalogueImage("image/jpeg", Jpeg, Sha1));
                images.Setup(r => r.GetAsync(It.Is<long>(id => id != 7), It.IsAny<CancellationToken>()))
                      .ReturnsAsync((CatalogueImage?)null);
                services.AddSingleton(images.Object);
            });
        }
    }
}
