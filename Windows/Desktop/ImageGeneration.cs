using static L10n;
using System.Net.Http.Json;
using System.Text.Json;
using SkiaSharp;

static class ImageGeneration
{
    internal const string GoogleModel = "gemini-nano-banana-3";
    private const string OpenAIModel = "gpt-image-2.6-flare";
    public static string Name(Engine engine) => engine.Gemini ? "Nano Banana 3" : "GPT Image 2.6 Flare";
    private static readonly HttpClient Http = new() { Timeout = Timeout.InfiniteTimeSpan };

    internal static async Task<IReadOnlyList<(string Name, string Id)>> GoogleCatalog(string key, CancellationToken token)
    {
        var results = new List<(string Name, string Id)>();
        var visited = new HashSet<string>();
        var ids = new HashSet<string>();
        string pageToken = "";
        do
        {
            var url = "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000";
            if (pageToken.Length > 0) url += "&pageToken=" + Uri.EscapeDataString(pageToken);
            using var request = new HttpRequestMessage(HttpMethod.Get, url);
            request.Headers.Add("x-goog-api-key", key);
            using var response = await Send(Http, request, token);
            if (!response.IsSuccessStatusCode)
                throw new CatalogFailure((int)response.StatusCode switch
                {
                    401 or 403 => T("Google отклонил доступ. Проверьте ключ и разрешения проекта.", "Google denied access. Check the API key and project permissions."),
                    429 => T("Лимит Google API. Проверьте квоту или повторите позже.", "Google API rate limit. Check your quota or retry later."),
                    _ => T("Не удалось загрузить каталог Google. Повторите позже.", "Could not load the Google catalog. Retry later.")
                });
            using var json = JsonDocument.Parse(await response.Content.ReadAsStringAsync(token));
            if (json.RootElement.TryGetProperty("models", out var models))
            foreach (var row in models.EnumerateArray())
            {
                var id = (row.GetProperty("name").GetString() ?? "").Split('/').Last();
                if (!id.StartsWith("gemini-", StringComparison.Ordinal) ||
                    (!id.Contains("nano-banana") && !id.Contains("-image"))) continue;
                var name = row.TryGetProperty("displayName", out var display) ? display.GetString() : null;
                if (ids.Add(id)) results.Add((name ?? id, id));
            }
            pageToken = json.RootElement.TryGetProperty("nextPageToken", out var next) ? next.GetString() ?? "" : "";
        } while (pageToken.Length > 0 && visited.Add(pageToken));
        return results;
    }

    private sealed record ReferenceImage(byte[] Bytes, string Mime, string Extension);

    private static async Task<ReferenceImage> ReadReference(string path, CancellationToken token)
    {
        var extension = Path.GetExtension(path).ToLowerInvariant();
        var mime = extension switch
        {
            ".png" => "image/png",
            ".jpg" or ".jpeg" => "image/jpeg",
            ".webp" => "image/webp",
            _ => throw new InvalidOperationException(T("Выбери образец в формате PNG, JPEG или WebP.", "Choose a PNG, JPEG, or WebP image."))
        };
        await using var source = File.OpenRead(path);
        if (source.Length is <= 0 or > 10 * 1024 * 1024)
            throw new InvalidOperationException(T("Файл образца должен быть непустым и не больше 10 МБ.", "The reference file must be non-empty and at most 10 MB."));
        var bytes = new byte[source.Length];
        await source.ReadExactlyAsync(bytes, token);
        Validate(bytes, extension.TrimStart('.'));
        return new(bytes, mime, extension);
    }

    public static async Task<string> Generate(Engine engine, string prompt, string key, string folder, CancellationToken token, string? reference = null, HttpClient? client = null, string? googleModel = null)
    {
        if (!engine.Gemini && !engine.Codex) throw new InvalidOperationException(T("Выбери Google или OpenAI.", "Choose Google or OpenAI."));
        var edits = engine.Codex && reference is not null;
        using var request = new HttpRequestMessage(HttpMethod.Post, engine.Gemini
            ? "https://generativelanguage.googleapis.com/v1beta/interactions"
            : "https://api.openai.com/v1/images/" + (edits ? "edits" : "generations"));
        var sample = reference is null ? null : await ReadReference(reference, token);
        if (engine.Gemini)
        {
            request.Headers.Add("x-goog-api-key", key);
            var input = new List<object> { new { type = "text", text = prompt } };
            if (sample is { } image)
                input.Add(new { type = "image", mime_type = image.Mime, data = Convert.ToBase64String(image.Bytes) });
            request.Content = JsonContent.Create(new { model = string.IsNullOrWhiteSpace(googleModel) ? GoogleModel : googleModel.Trim(), input, store = false });
        }
        else
        {
            request.Headers.Authorization = new System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", key);
            if (sample is { } image)
            {
                var form = new MultipartFormDataContent();
                request.Content = form;
                form.Add(new StringContent(OpenAIModel), "model");
                form.Add(new StringContent(prompt), "prompt");
                form.Add(new StringContent("png"), "output_format");
                var imagePart = new ByteArrayContent(image.Bytes);
                imagePart.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue(image.Mime);
                form.Add(imagePart, "image", "reference" + image.Extension);
            }
            else request.Content = JsonContent.Create(new { model = OpenAIModel, prompt, n = 1, output_format = "png" });
        }
        using var result = await Send(client ?? Http, request, token);
        if (!result.IsSuccessStatusCode)
        {
            var reason = $"API: HTTP {(int)result.StatusCode}.";
            try
            {
                using var body = JsonDocument.Parse(await result.Content.ReadAsStringAsync(token));
                if (body.RootElement.TryGetProperty("error", out var error) && error.TryGetProperty("message", out var message))
                    reason = message.GetString()?.Replace(key, T("[ключ скрыт]", "[key redacted]")) ?? reason;
            }
            catch (JsonException) { }
            throw new InvalidOperationException(reason);
        }
        using var document = JsonDocument.Parse(await result.Content.ReadAsStringAsync(token));
        var root = document.RootElement;
        string extension;
        byte[] bytes;
        if (engine.Codex)
        {
            if (!root.TryGetProperty("data", out var images) || images.ValueKind != JsonValueKind.Array ||
                images.GetArrayLength() == 0 || !images[0].TryGetProperty("b64_json", out var encoded))
                throw new InvalidOperationException(T("OpenAI API вернул ответ без картинки.", "OpenAI API returned no image."));
            bytes = encoded.GetBytesFromBase64();
            extension = "png";
        }
        else
        {
            var image = root.TryGetProperty("output_image", out var direct) && direct.ValueKind == JsonValueKind.Object
                ? direct : default;
            if (image.ValueKind == JsonValueKind.Undefined && root.TryGetProperty("steps", out var steps))
            {
                foreach (var step in steps.EnumerateArray())
                    if (step.TryGetProperty("content", out var content))
                        foreach (var part in content.EnumerateArray())
                            if (part.TryGetProperty("type", out var type) && type.GetString() == "image") image = part;
            }
            if (image.ValueKind == JsonValueKind.Undefined || !image.TryGetProperty("data", out var data))
                throw new InvalidOperationException(T("Gemini API вернул ответ без картинки.", "Gemini API returned no image."));
            extension = image.GetProperty("mime_type").GetString() switch
            {
                "image/png" => "png",
                "image/jpeg" => "jpg",
                "image/webp" => "webp",
                _ => throw new InvalidOperationException(T("Gemini API вернул неподдерживаемый формат картинки.", "Gemini API returned an unsupported image format."))
            };
            bytes = data.GetBytesFromBase64();
        }
        if (bytes.Length == 0) throw new InvalidOperationException(T("API вернул пустую картинку.", "The API returned an empty image."));
        Validate(bytes, extension);
        token.ThrowIfCancellationRequested();
        var path = Path.Combine(folder, $"Chernushka-{Guid.NewGuid().ToString("N")[..12]}.{extension}");
        await using var file = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
        try { await file.WriteAsync(bytes, token); }
        catch { file.Close(); File.Delete(path); throw; }
        return path;
    }

    internal sealed class CatalogFailure(string message) : InvalidOperationException(message);

    private static async Task<HttpResponseMessage> Send(HttpClient http, HttpRequestMessage request, CancellationToken token)
    {
        try { return await http.SendAsync(request, token); }
        catch (HttpRequestException)
        {
            throw new CatalogFailure(T("Не удалось подключиться к API. Проверьте интернет и повторите.",
                "Could not reach the API. Check your connection and retry."));
        }
    }

    internal static void Validate(byte[] bytes, string expected)
    {
        var format = expected switch
        {
            "png" => SKEncodedImageFormat.Png,
            "jpeg" or "jpg" => SKEncodedImageFormat.Jpeg,
            "webp" => SKEncodedImageFormat.Webp,
            _ => (SKEncodedImageFormat?)null
        };
        var failure = new InvalidOperationException(T("Изображение повреждено или его формат не совпадает с объявленным.",
            "The image is corrupt or does not match its declared format."));
        using var stream = new SKMemoryStream(bytes);
        using var codec = SKCodec.Create(stream);
        if (codec is null || codec.EncodedFormat != format || codec.Info.Width is < 1 or > 8192 ||
            codec.Info.Height is < 1 or > 8192) throw failure;
        using var bitmap = new SKBitmap(codec.Info.Width, codec.Info.Height);
        for (int frame = 0; frame < Math.Max(1, codec.FrameCount); frame++)
        {
            var opts = new SKCodecOptions(frame);
            if (codec.GetPixels(bitmap.Info, bitmap.GetPixels(), opts) != SKCodecResult.Success) throw failure;
        }
    }

}
