using FolderLens.Core;
using FolderLens.Infrastructure;
using Xunit;

namespace FolderLens.UnitTests;

public sealed class ClassificationTests
{
    [Theory]
    [InlineData("UTF-8 中文\n等一下",true)]
    [InlineData("one\t2\r\n",true)]
    [InlineData("GIF89a abc",false)]
    [InlineData("\u0000abc",false)]
    [InlineData("%PDF-1.7\n",false)]
    [InlineData("\u0001abc",false)]
    [InlineData("\uFFFDabc",false)]
    [InlineData("\r\n",false)]
    public void ProbeRequiresRecognizableText(string text,bool expected)=>Assert.Equal(expected,ExtensionlessText.IsReadable(text));

    [Theory]
    [InlineData("image",false)]
    [InlineData("all",false)]
    [InlineData("pdf",false)]
    [InlineData("audio",true)]
    [InlineData("text",true)]
    [InlineData("video",true)]
    public void BrowseOnlyNeedsClassificationForAmbiguousKinds(string category,bool expected)=>
        Assert.Equal(expected,MetadataDemand.ForClassification(new(){Kinds=FileCategories.Kinds(category)}));
}
