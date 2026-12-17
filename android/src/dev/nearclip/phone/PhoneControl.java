package dev.nearclip.phone;

import android.accessibilityservice.*;
import android.app.KeyguardManager;
import android.content.*;
import android.graphics.*;
import android.os.*;
import android.view.*;
import android.view.accessibility.AccessibilityEvent;
import android.view.inputmethod.EditorInfo;
import android.widget.*;
import java.io.*;
import java.net.*;
import java.util.Base64;

public final class PhoneControl extends AccessibilityService {
    static PhoneControl instance;
    String status="Ready to scan.";
    private final Handler main=new Handler(Looper.getMainLooper());
    private Socket socket;
    private WindowManager wm;
    private View pointer,stopButton;
    private boolean active,held;
    private float x,y,sx,sy;
    private long scrollAt;
    private final BroadcastReceiver lock=new BroadcastReceiver(){
        @Override public void onReceive(Context c,Intent i){stop();}
    };
    @Override protected void onServiceConnected(){
        instance=this;wm=getSystemService(WindowManager.class);
        registerReceiver(lock,new IntentFilter(Intent.ACTION_SCREEN_OFF),RECEIVER_NOT_EXPORTED);
    }
    @Override public void onAccessibilityEvent(AccessibilityEvent event){}
    @Override public void onInterrupt(){stop();}
    @Override public void onDestroy(){
        stop();
        if(instance==this){unregisterReceiver(lock);instance=null;}
        super.onDestroy();
    }
    private void say(String text){status=text;Toast.makeText(this,text,Toast.LENGTH_SHORT).show();}
    void stop(){
        Socket old=socket;socket=null;
        if(old!=null)try{old.close();}catch(IOException ignored){}
        active=held=false;
        if(pointer!=null){wm.removeView(pointer);pointer=null;}
        if(stopButton!=null){wm.removeView(stopButton);stopButton=null;}
        status="Ready to scan.";
    }
    void connect(String invite){
        stop();
        Socket client=new Socket();socket=client;status="Connecting…";
        new Thread(()->{
            try(client){
                client.connect(Channel.address(invite),5000);
                client.setSoTimeout(4500);client.setTcpNoDelay(true);
                DataInputStream input=new DataInputStream(client.getInputStream());
                Channel link=new Channel(Base64.getDecoder().decode(invite.split("[|]")[3]),input,client.getOutputStream());
                if(!"ready".equals(link.read(input)))throw new IOException();
                main.post(()->{if(client==socket)showStop();});
                while(!client.isClosed()){
                    String event=link.read(input);
                    if(!"ping".equals(event))main.post(()->{if(client==socket)handle(event);});
                }
            }catch(Exception ignored){}
            finally{main.post(()->{if(client==socket){stop();say("Disconnected. Scan a new code to reconnect.");}});}
        },"NearClip phone").start();
    }
    private WindowManager.LayoutParams params(boolean touch){
        int flags=WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE|WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN;
        if(!touch)flags|=WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE;
        WindowManager.LayoutParams p=new WindowManager.LayoutParams(-2,-2,WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,flags,PixelFormat.TRANSLUCENT);
        p.gravity=Gravity.TOP|Gravity.LEFT;
        return p;
    }
    private int dp(int n){return Math.round(n*getResources().getDisplayMetrics().density);}
    private void showStop(){
        if(getSystemService(KeyguardManager.class).isKeyguardLocked()){stop();return;}
        Button b=new Button(this);b.setText("NearClip · Stop");b.setAllCaps(false);b.setOnClickListener(v->stop());
        WindowManager.LayoutParams p=params(true);p.y=dp(40);p.x=dp(10);
        wm.addView(b,p);stopButton=b;say("Connected. Move to Android at the top of your Mac.");
    }
    private void drag(float x1,float y1,float x2,float y2,int duration){
        Path path=new Path();path.moveTo(x1,y1);
        if(x1!=x2 || y1!=y2)path.lineTo(x2,y2);
        dispatchGesture(new GestureDescription.Builder().addStroke(new GestureDescription.StrokeDescription(path,0,duration)).build(),null,null);
    }
    private void handle(String event){
        if(stopButton==null || getSystemService(KeyguardManager.class).isKeyguardLocked()){stop();return;}
        Rect r=wm.getCurrentWindowMetrics().getBounds();
        int w=r.width(),h=r.height();
        if("exit".equals(event)){
            if(pointer!=null){wm.removeView(pointer);pointer=null;}
            active=held=false;return;
        }
        if("enter".equals(event) && !active){
            x=w/2f;y=h/2f;
            View dot=new View(this){
                protected void onDraw(Canvas c){
                    Paint pen=new Paint(Paint.ANTI_ALIAS_FLAG);pen.setColor(Color.WHITE);
                    c.drawCircle(dp(10),dp(10),dp(9),pen);pen.setColor(0xff007e8a);c.drawCircle(dp(10),dp(10),dp(7),pen);
                }
            };
            WindowManager.LayoutParams p=params(false);p.width=p.height=dp(20);p.x=(int)x-dp(10);p.y=(int)y-dp(10);
            wm.addView(dot,p);pointer=dot;active=true;return;
        }
        if(!active)return;
        String[] words=event.split(" ");
        switch(words[0]){
        case "move":
            float scale=getResources().getDisplayMetrics().density;
            x=Math.max(0,Math.min(w-1,x+Integer.parseInt(words[1])*scale));
            y=Math.max(0,Math.min(h-1,y+Integer.parseInt(words[2])*scale));
            WindowManager.LayoutParams p=(WindowManager.LayoutParams)pointer.getLayoutParams();
            p.x=(int)x-dp(10);p.y=(int)y-dp(10);wm.updateViewLayout(pointer,p);break;
        case "down":held=true;sx=x;sy=y;break;
        case "up":if(held){held=false;drag(sx,sy,x,y,Math.hypot(sx-x,sy-y)<dp(5)?45:220);}break;
        case "back":performGlobalAction(GLOBAL_ACTION_BACK);break;
        case "scroll":
            long now=SystemClock.uptimeMillis();
            int sign=Integer.signum(Integer.parseInt(words[1]));
            if(sign!=0 && now-scrollAt>135){
                scrollAt=now;
                float start=Math.max(h*.25f,Math.min(y,h*.75f));drag(x,start,x,start+sign*h*.21f,115);
            }break;
        case "delete":case "return":case "text":
            InputMethod im=getInputMethod();if(im==null)return;
            EditorInfo field=im.getCurrentInputEditorInfo();
            InputMethod.AccessibilityInputConnection connection=im.getCurrentInputConnection();
            if(field==null || connection==null || !ordinaryField(field.inputType))return;
            if("delete".equals(event))connection.deleteSurroundingText(1,0);
            else if("return".equals(event))connection.commitText("\n",1,null);
            else connection.commitText(new String(Base64.getDecoder().decode(words[1]),java.nio.charset.StandardCharsets.UTF_8),1,null);
        }
    }
    static boolean ordinaryField(int type){
        int cls=type&15,variation=type&0xff0;
        return (cls==1 && variation!=0x80 && variation!=0x90 && variation!=0xe0) || (cls==2 && variation==0);
    }
}
