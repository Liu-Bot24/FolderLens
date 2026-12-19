using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace FolderLens.App;

internal sealed record QuickPage(ImageSource? Image,string? Text,string Info,int Pages=1);

/// A modal look at one file, with no second browser selection or navigation history.
internal sealed class QuickPreviewDialog
{
    internal ContentDialog Dialog {get;}
    private readonly Grid panel;
    private readonly TextBlock title=new(){FontSize=18,FontWeight=Microsoft.UI.Text.FontWeights.SemiBold,TextTrimming=TextTrimming.CharacterEllipsis};
    private readonly TextBlock info=new(){FontSize=12,Opacity=.75,TextTrimming=TextTrimming.CharacterEllipsis};
    private readonly Image picture=new(){Stretch=Stretch.Uniform};
    private readonly TextBlock body=new(){FontSize=15,TextWrapping=TextWrapping.Wrap,IsTextSelectionEnabled=true};
    private readonly ScrollViewer reader=new(){VerticalScrollBarVisibility=ScrollBarVisibility.Auto,HorizontalScrollMode=ScrollMode.Disabled,Visibility=Visibility.Collapsed};
    private readonly TextBlock problem=new(){TextWrapping=TextWrapping.Wrap,HorizontalAlignment=HorizontalAlignment.Center,VerticalAlignment=VerticalAlignment.Center};
    private readonly ProgressRing busy=new(){Width=28,Height=28,HorizontalAlignment=HorizontalAlignment.Center,VerticalAlignment=VerticalAlignment.Center};
    internal int Page {get;private set;}
    internal QuickPage? VisiblePage {get;private set;}
    internal bool Failed=>problem.Text.Length!=0;
    internal Task Loading {get;private set;}=Task.CompletedTask;
    private Func<int,CancellationToken,Task<QuickPage>>? load;
    private CancellationToken token;
    internal int PixelWidth {get;}
    internal int PixelHeight {get;}

    internal QuickPreviewDialog(FrameworkElement shell,string name)
    {
        var root=shell.XamlRoot;
        double width=Math.Clamp(root.Size.Width-136,220,1000);
        double height=Math.Clamp(root.Size.Height-248,120,760);
        PixelWidth=Math.Clamp((int)Math.Ceiling(width*root.RasterizationScale),32,3072);
        PixelHeight=Math.Clamp((int)Math.Ceiling(height*root.RasterizationScale),32,3072);
        title.Text=name;title.MaxWidth=width;
        var heading=new StackPanel{Spacing=3,MaxWidth=width};
        heading.Children.Add(title);heading.Children.Add(info);
        panel=new Grid{Width=width,Height=height};
        reader.Content=body;
        panel.Children.Add(picture);panel.Children.Add(reader);panel.Children.Add(problem);panel.Children.Add(busy);
        Dialog=new ContentDialog{XamlRoot=root,RequestedTheme=shell.ActualTheme,Title=heading,Content=panel,CloseButtonText="关闭"};
        Dialog.Resources["ContentDialogMaxWidth"]=1064d;
        Dialog.Resources["ContentDialogMaxHeight"]=968d;
        AutomationProperties.SetAutomationId(Dialog,"QuickPreview");
        Dialog.PrimaryButtonClick+=(_,e)=>{e.Cancel=true;Move(-1);};
        Dialog.SecondaryButtonClick+=(_,e)=>{e.Cancel=true;Move(1);};
        Dialog.PreviewKeyDown+=(_,e)=>
        {
            if(!e.Handled&&HandleKey(e.Key,MainWindow.ViewerModifiers(),e.KeyStatus.WasKeyDown))e.Handled=true;
        };
    }

    internal bool HandleKey(VirtualKey key,VirtualKeyModifiers modifiers,bool repeated=false)
    {
        if(modifiers!=VirtualKeyModifiers.None)return false;
        if(key is VirtualKey.Space or VirtualKey.Escape)
        {
            if(!repeated)Dialog.Hide();
            return true;
        }
        if(VisiblePage is not {Pages:>1})return false;
        if(key is VirtualKey.PageDown or VirtualKey.Right){Move(1);return true;}
        if(key is VirtualKey.PageUp or VirtualKey.Left){Move(-1);return true;}
        return false;
    }

    internal async Task Show(Func<int,CancellationToken,Task<QuickPage>> loader,CancellationToken cancellation)
    {
        using var stop=CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        load=loader;token=stop.Token;
        var dispatcher=Dialog.DispatcherQueue;
        using var registration=cancellation.Register(()=>dispatcher.TryEnqueue(()=>Dialog.Hide()));
        Dialog.Opened+=(_,_)=>Loading=Present(0);
        Dialog.Closing+=(_,_)=>stop.Cancel();
        void Resize(XamlRoot root,XamlRootChangedEventArgs _)
        {
            panel.Width=Math.Clamp(root.Size.Width-136,220,1000);
            panel.Height=Math.Clamp(root.Size.Height-248,120,760);
            title.MaxWidth=panel.Width;
            ((StackPanel)Dialog.Title).MaxWidth=panel.Width;
        }
        var root=Dialog.XamlRoot;
        root.Changed+=Resize;
        try{await Dialog.ShowAsync();}
        finally
        {
            root.Changed-=Resize;
            stop.Cancel();await Loading;
            load=null;picture.Source=null;reader.Content=null;
        }
    }

    internal void Move(int delta)
    {
        int page=Page+delta;
        if(!Loading.IsCompleted||VisiblePage is null||token.IsCancellationRequested||page<0||page>=VisiblePage.Pages)return;
        Loading=Present(page);
    }

    private async Task Present(int page)
    {
        if(token.IsCancellationRequested||load is null)return;
        Dialog.IsPrimaryButtonEnabled=Dialog.IsSecondaryButtonEnabled=false;
        busy.IsActive=true;problem.Text="";
        try
        {
            var next=await load(page,token);
            if(token.IsCancellationRequested)return;
            VisiblePage=next;Page=page;
            picture.Source=next.Image;
            body.Text=next.Text??"";
            reader.Visibility=next.Text is null?Visibility.Collapsed:Visibility.Visible;
            info.Text=next.Info;
            Dialog.PrimaryButtonText=next.Pages>1?"上一页":"";
            Dialog.SecondaryButtonText=next.Pages>1?"下一页":"";
        }
        catch(OperationCanceledException) when(token.IsCancellationRequested){ }
        catch(Exception error)
        {
            if(!token.IsCancellationRequested)
            {
                if(VisiblePage is null)problem.Text=UserMessages.Error(error);
                else info.Text=$"第 {Page+1} / {VisiblePage.Pages} 页 · {UserMessages.Error(error)}";
            }
        }
        finally
        {
            busy.IsActive=false;
            Dialog.IsPrimaryButtonEnabled=Page>0;
            Dialog.IsSecondaryButtonEnabled=Page+1<(VisiblePage?.Pages??0);
        }
    }
}
