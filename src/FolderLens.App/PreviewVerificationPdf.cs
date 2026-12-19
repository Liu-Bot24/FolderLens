using System.Text;

namespace FolderLens.App;

internal static class PreviewVerificationPdf
{
    internal static byte[] TwoPages()
    {
        var s=new StringBuilder("%PDF-1.4\n");
        var offsets=new List<int>();
        void Add(string body){offsets.Add(s.Length);s.Append($"{offsets.Count} 0 obj\n{body}\nendobj\n");}
        Add("<< /Type /Catalog /Pages 2 0 R >>");
        Add("<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>");
        Add("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 200] /Resources << >> /Contents 5 0 R >>");
        Add("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 400] /Resources << >> /Contents 6 0 R >>");
        foreach(string drawing in new[]{"1 0 0 rg 0 0 400 200 re f\n","0 1 0 rg 0 0 200 400 re f\n"})
            Add($"<< /Length {drawing.Length} >>\nstream\n{drawing}endstream");
        int xref=s.Length;
        s.Append("xref\n0 7\n0000000000 65535 f \n");
        foreach(int offset in offsets)s.Append($"{offset:D10} 00000 n \n");
        s.Append($"trailer\n<< /Size 7 /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n");
        return Encoding.ASCII.GetBytes(s.ToString());
    }
}
