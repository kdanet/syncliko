using Windows.Win32;
using Windows.Win32.Graphics.Imaging;
using Windows.Win32.System.Com;

namespace Syncliko.Agent;

/// <summary>Reads PNG and JPEG with the codecs of Windows (WIC).</summary>
sealed unsafe class Wic : IDecoder
{
    public Pixels? Decode(byte[] file)
    {
        IWICImagingFactory* factory = null;
        IStream* stream = null;
        IWICBitmapDecoder* decoder = null;
        IWICBitmapFrameDecode* frame = null;
        IWICBitmapSource* bgra = null;
        try
        {
            PInvoke.CoCreateInstance(PInvoke.CLSID_WICImagingFactory, null, CLSCTX.CLSCTX_INPROC_SERVER, out factory).ThrowOnFailure();
            stream = PInvoke.SHCreateMemStream(file);
            if (stream is null) return null;
            decoder = factory->CreateDecoderFromStream(stream, null, WICDecodeOptions.WICDecodeMetadataCacheOnDemand);
            decoder->GetFrame(0, &frame);
            // Before anything is unpacked: a small file can hold a huge picture.
            frame->GetSize(out var width, out var height);
            if (!Pixels.Fits(width, height)) return null;
            var format = PInvoke.GUID_WICPixelFormat32bppBGRA;
            PInvoke.WICConvertBitmapSource(&format, (IWICBitmapSource*)frame, &bgra).ThrowOnFailure();
            var pixels = new byte[width * height * 4];
            bgra->CopyPixels(null, width * 4, pixels);
            var p = new Pixels((int)width, (int)height, pixels);
            return Pictures.TypeOf(file) == "image/jpeg" ? Pictures.Upright(p, Pictures.Orientation(file)) : p;
        }
        // Damaged. Windows has an error for every way, and .NET makes many kinds of exceptions of them.
        catch (Exception) { return null; }
        finally
        {
            if (bgra is not null) bgra->Release();
            if (frame is not null) frame->Release();
            if (decoder is not null) decoder->Release();
            if (stream is not null) stream->Release();
            if (factory is not null) factory->Release();
        }
    }
}
