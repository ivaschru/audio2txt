using System.Text;
using PdfSharp.Drawing;
using PdfSharp.Pdf;

namespace Audio2TXT;

internal static partial class TranscriptExport
{
    private static void Pdf(string path, string title, IEnumerable<string> lines)
    {
        using var doc = new PdfDocument();
        doc.Info.Title = title;
        var font = new XFont("Segoe UI", 10);
        var heading = new XFont("Segoe UI", 15, XFontStyleEx.Bold);
        var page = doc.AddPage();
        var graphics = XGraphics.FromPdfPage(page);
        double y = 44;
        try
        {
            foreach (var paragraph in new[] { title }.Concat(lines).Select((text, i) => (text, font: i == 0 ? heading : font)))
            {
                foreach (var logical in paragraph.text.Replace("\r", "").Split('\n'))
                {
                    var current = new StringBuilder();
                    foreach (var character in logical.EnumerateRunes())
                    {
                        var next = character.ToString();
                        if (current.Length > 0 && graphics.MeasureString(current.ToString() + next, paragraph.font).Width > page.Width.Point - 88)
                        {
                            Draw(current.ToString(), paragraph.font);
                            current.Clear();
                        }
                        current.Append(next);
                    }
                    if (current.Length > 0) Draw(current.ToString(), paragraph.font);
                }
                y += 6;
            }
            graphics.Dispose();
            doc.Save(path);
        }
        finally { graphics.Dispose(); }

        void Draw(string value, XFont face)
        {
            if (y > page.Height.Point - 44)
            {
                graphics.Dispose();
                page = doc.AddPage();
                graphics = XGraphics.FromPdfPage(page);
                y = 44;
            }
            graphics.DrawString(value, face, XBrushes.Black, new XPoint(44, y));
            y += face.Size + 4;
        }
    }
}
