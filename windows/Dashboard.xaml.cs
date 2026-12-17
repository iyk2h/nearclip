using W=System.Windows;
using Media=System.Windows.Media;

namespace NearClip;

public partial class Dashboard : System.Windows.Controls.UserControl
{
    public Dashboard(){
        InitializeComponent();
        PaintTheme(false);
        Activity.Click+=(_,_)=>{
            Show(LogPanel,!Open(LogPanel));
            if(Open(LogPanel)){LogPanel.UpdateLayout();LogPanel.BringIntoView();History.ScrollToEnd();}
        };
        LayoutButton.Click+=(_,_)=>{
            Show(Arrangement,!Open(Arrangement));
            LayoutButton.Content=Open(Arrangement)?"Screen Layout ▾":"Screen Layout ▸";
        };
        Prefs.Click+=(_,_)=>Preferences(true);
        Done.Click+=(_,_)=>Preferences(false);
        Drag(LeftDisplay,RightDisplay);
        Drag(RightDisplay,LeftDisplay);
    }
    internal static bool Open(W.UIElement e)=>e.Visibility==W.Visibility.Visible;
    internal static void Show(W.UIElement e,bool show)=>e.Visibility=show?W.Visibility.Visible:W.Visibility.Collapsed;
    internal void Preferences(bool on){
        Show(Main,!on);Show(Prefs,!on);Show(Done,on);Show(Settings,on);
        Show(Mark,!on);
        if(on)Status.Text="Preferences";
        Show(Session,!on && Open(Device));
        Status.BringIntoView();
    }
    void Drag(W.Controls.Border a,W.Controls.Border b){
        a.MouseLeftButtonDown+=(_,_)=>{if(Swap.IsEnabled)a.CaptureMouse();};
        a.MouseMove+=(_,e)=>{
            if(a.IsMouseCaptured)a.RenderTransform=new Media.TranslateTransform(
                Math.Clamp(e.GetPosition(Arrangement).X-a.TranslatePoint(new W.Point(0,0),Arrangement).X-a.ActualWidth/2+
                a.RenderTransform.Value.OffsetX,-Arrangement.ActualWidth/2,Arrangement.ActualWidth/2),0);
        };
        a.LostMouseCapture+=(_,_)=>a.RenderTransform=Media.Transform.Identity;
        a.MouseLeftButtonUp+=(_,e)=>{
            if(!a.IsMouseCaptured)return;
            var target=e.GetPosition(b);
            a.ReleaseMouseCapture();
            if(Swap.IsEnabled && target.X>=0 && target.X<=b.ActualWidth && target.Y>=0 && target.Y<=b.ActualHeight)
                Swap.RaiseEvent(new W.RoutedEventArgs(W.Controls.Button.ClickEvent));
        };
    }
    internal void PaintTheme(bool dark){
        void Set(string name,string day,string night){
            Resources[name]=new Media.SolidColorBrush((Media.Color)Media.ColorConverter.ConvertFromString(dark?night:day));
        }
        Set("Surface","#F5F5F7","#303032");Set("Ink","#222326","#EEEEEF");
        Set("Muted","#62646A","#B2B2B7");Set("Panel","#FFFFFF","#252527");
        Set("ButtonFill","#FAFAFB","#545458");Set("Track","#BBBDC2","#616164");
        Set("Field","#F4F5F7","#1C1C1E");Set("Edge","#DDDEE2","#434346");
        Set("Accent","#007B87","#18CFD7");Set("Ready","#167A38","#40DA73");
    }
    internal void SetPair(bool paired,string name){
        Show(Device,paired);Show(PairPanel,!paired);Show(Session,paired && Open(Main));
        NameLabel.Text=name;
        Show(Tools,paired);
        Privacy.Text=paired?"Encrypted direct connection · No clipboard history":
            "Pair only if the six digits match on both screens. Mac build 97 or later keeps your other devices.";
    }
    internal void Displays(bool macLeft){
        LeftName.Text=macLeft?NameLabel.Text:"This PC";RightName.Text=macLeft?"This PC":NameLabel.Text;
        LeftDisplay.SetResourceReference(W.Controls.Border.BorderBrushProperty,macLeft?"Accent":"Muted");
        RightDisplay.SetResourceReference(W.Controls.Border.BorderBrushProperty,macLeft?"Muted":"Accent");
    }
}
