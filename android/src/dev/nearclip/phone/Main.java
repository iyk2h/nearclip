package dev.nearclip.phone;

import android.app.*;
import android.content.*;
import android.graphics.*;
import android.hardware.Camera;
import android.os.Bundle;
import android.view.*;
import android.widget.*;
import com.google.zxing.*;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;

@SuppressWarnings("deprecation")
public class Main extends Activity {
    Camera camera;
    TextureView preview;
    TextView status;
    Button scan;
    private int dp(int n){return Math.round(n*getResources().getDisplayMetrics().density);}
    private TextView label(LinearLayout col,String text,int size){
        TextView t=new TextView(this);t.setTextSize(size);t.setText(text);t.setTextColor(0xff19262c);
        t.setPadding(0,dp(10),0,dp(10));col.addView(t);return t;
    }
    private Button button(LinearLayout col,String name,View.OnClickListener action){
        Button b=new Button(this);b.setText(name);b.setAllCaps(false);b.setOnClickListener(action);
        col.addView(b,-1,dp(56));return b;
    }
    @Override public void onCreate(Bundle state){
        super.onCreate(state);
        ScrollView scroll=new ScrollView(this);
        LinearLayout col=new LinearLayout(this);col.setOrientation(LinearLayout.VERTICAL);
        col.setPadding(dp(24),dp(36),dp(24),dp(52));scroll.addView(col);setContentView(scroll);
        label(col,"NearClip",32).setTypeface(Typeface.DEFAULT_BOLD);
        label(col,"Control this phone from your Mac",20);
        label(col,"Accessibility lets the connected Mac tap, scroll, go back and type in ordinary text fields. NearClip does not request access to screen contents. Only scan a code from your own Mac. Tap Stop at any time.",15);
        status=label(col,"",15);
        button(col,"Open accessibility settings",v->startActivity(new Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS)));
        label(col,"On your Mac, open the NearClip menu and choose Connect Android. Keep both devices on the same private network.",15);
        scan=button(col,"Scan Mac code",v->{
            if(PhoneControl.instance==null){status.setText("Enable NearClip in Accessibility first.");return;}
            if(checkSelfPermission(android.Manifest.permission.CAMERA)!=0){requestPermissions(new String[]{android.Manifest.permission.CAMERA},1);return;}
            startCamera();
        });
        preview=new TextureView(this);preview.setVisibility(View.GONE);
        col.addView(preview,-1,dp(260));
        preview.setSurfaceTextureListener(new TextureView.SurfaceTextureListener(){
            public void onSurfaceTextureAvailable(SurfaceTexture t,int w,int h){open(t);}
            public void onSurfaceTextureUpdated(SurfaceTexture t){}
            public void onSurfaceTextureSizeChanged(SurfaceTexture t,int w,int h){}
            public boolean onSurfaceTextureDestroyed(SurfaceTexture t){closeCamera();return true;}
        });
        button(col,"Stop",v->{closeCamera(); if(PhoneControl.instance!=null)PhoneControl.instance.stop();refresh();});
    }
    private void refresh(){status.setText(PhoneControl.instance==null?"Accessibility is off.":PhoneControl.instance.status);}
    @Override protected void onResume(){super.onResume();refresh();}
    @Override protected void onPause(){closeCamera();super.onPause();}
    @Override public void onRequestPermissionsResult(int code,String[] permissions,int[] results){
        super.onRequestPermissionsResult(code,permissions,results);
        if(code==1 && results.length>0 && results[0]==0)startCamera();
    }
    private void startCamera(){
        preview.setVisibility(View.VISIBLE);preview.requestRectangleOnScreen(new Rect(0,0,100,dp(260)));
        if(preview.isAvailable())open(preview.getSurfaceTexture());
    }
    private void closeCamera(){
        if(camera!=null){camera.setPreviewCallback(null);camera.stopPreview();camera.release();camera=null;}
        preview.setVisibility(View.GONE);
    }
    private void open(SurfaceTexture surface){
        if(camera!=null)return;
        try{
            camera=Camera.open(); Camera.Parameters params=camera.getParameters();
            if(params.getSupportedFocusModes().contains("continuous-picture"))params.setFocusMode("continuous-picture");
            camera.setParameters(params);camera.setDisplayOrientation(90);camera.setPreviewTexture(surface);
            camera.setPreviewCallback(new Camera.PreviewCallback(){
                long next;
                public void onPreviewFrame(byte[] data,Camera c){
                    long now=android.os.SystemClock.elapsedRealtime();if(c!=camera || now<next)return;next=now+250;
                    Camera.Size s=c.getParameters().getPreviewSize();
                    String invite;
                    try{
                        LuminanceSource src=new PlanarYUVLuminanceSource(data,s.width,s.height,0,0,s.width,s.height,false);
                        invite=new QRCodeReader().decode(new BinaryBitmap(new HybridBinarizer(src))).getText();
                        Channel.address(invite);
                    }catch(Exception ignored){return;}
                    closeCamera();
                    new AlertDialog.Builder(Main.this).setTitle("Allow this Mac to control your phone?")
                        .setMessage("Mac at "+invite.split("[|]")[1]+" can tap, scroll and type until you stop or lock the phone.")
                        .setNegativeButton("Cancel",null).setPositiveButton("Connect",(d,i)->{
                            if(PhoneControl.instance!=null){PhoneControl.instance.connect(invite);refresh();}
                        }).show();
                }
            });
            camera.startPreview();
        }catch(Exception e){closeCamera();status.setText("Camera unavailable. Check camera permission and try again.");}
    }
}
