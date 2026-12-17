using System.Windows.Media.Imaging;
using W=System.Windows;
namespace NearClip;
static class ScreenChecks
{
    public static void Render(){
        var page=new Dashboard();
        var folder=Directory.CreateDirectory("screens").FullName;
        void Save(string state,int height=620){
            var size=new W.Size(640,height);
            page.Width=size.Width;page.Height=size.Height;
            page.Measure(size);page.Arrange(new W.Rect(size));page.UpdateLayout();
            var frame=new RenderTargetBitmap(640,height,96,96,W.Media.PixelFormats.Pbgra32);
            frame.Render(page);
            var png=new PngBitmapEncoder();
            png.Frames.Add(BitmapFrame.Create(frame));
            using var fs=File.Create(Path.Combine(folder,state+".png"));
            png.Save(fs);
        }
        page.SetPair(false,"");
        page.SearchNote.Text="On the Mac, open NearClip and choose Add Device…";
        if(page.Privacy.Text.Contains("replaces") || !Dashboard.Open(page.PairPanel))
            throw new InvalidOperationException("Check multi-device pairing instructions.");
        Save("pair");
        page.SetPair(true,"MacBook Pro");
        page.Status.Text="Connected";page.Mark.Text="\uE73E";
        page.InputSwitch.IsChecked=page.ClipboardSwitch.IsChecked=true;
        page.InputState.Text="Ready";
        page.InputState.SetResourceReference(W.Controls.TextBlock.ForegroundProperty,"Ready");
        page.ClipNote.Text="Received text · 14:37";
        page.InputNote.Text="Press Esc to return from the Mac.";
        if(!Dashboard.Open(page.AddMac) || page.Forget.Content?.ToString()!="Forget Mac…")
            throw new InvalidOperationException("Paired device actions are missing.");
        Save("home");
        page.PaintTheme(true);
        Save("dark");
        page.LayoutButton.RaiseEvent(new W.RoutedEventArgs(W.Controls.Button.ClickEvent));
        page.Displays(true);Save("layout",671);
        page.Prefs.RaiseEvent(new W.RoutedEventArgs(W.Controls.Button.ClickEvent));
        if(!Dashboard.Open(page.Settings) || Dashboard.Open(page.Main))throw new InvalidOperationException();
        Save("preferences");
    }
}
