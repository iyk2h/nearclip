package dev.nearclip.phone;

import java.io.*;
import java.net.*;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.Base64;
import javax.crypto.*;
import javax.crypto.spec.*;

final class Channel {
    private final byte[] key;
    private long seq;
    private static byte[] derive(String purpose,byte[] secret,byte[] challenge) throws Exception {
        Mac mac=Mac.getInstance("HmacSHA256");
        mac.init(new SecretKeySpec(secret,"HmacSHA256"));
        mac.update(("NearClip phone v1 "+purpose).getBytes(StandardCharsets.UTF_8));
        return mac.doFinal(challenge);
    }
    Channel(byte[] secret,DataInputStream input,OutputStream output) throws Exception {
        if(secret.length!=32)throw new IOException();
        byte[] challenge=new byte[32];input.readFully(challenge);
        key=derive("events",secret,challenge);
        output.write(derive("proof",secret,challenge));
        output.flush();
    }
    String read(DataInputStream input) throws Exception {
        int n=input.readInt();
        if(n<16 || n>2064)throw new IOException();
        byte[] bytes=new byte[n];input.readFully(bytes);
        Cipher c=Cipher.getInstance("AES/GCM/NoPadding");
        byte[] nonce=ByteBuffer.allocate(12).putInt(0).putLong(++seq).array();
        c.init(Cipher.DECRYPT_MODE,new SecretKeySpec(key,"AES"),new GCMParameterSpec(128,nonce));
        return new String(c.doFinal(bytes),StandardCharsets.UTF_8);
    }
    static InetSocketAddress address(String invite) throws Exception {
        String[] p=invite.split("[|]",-1);
        if(p.length!=4 || !"NC1".equals(p[0]) || !p[1].matches("[0-9]{1,3}(\\.[0-9]{1,3}){3}") ||
            !p[2].matches("[0-9]{1,5}") || Base64.getDecoder().decode(p[3]).length!=32)throw new IOException();
        InetAddress ip=InetAddress.getByName(p[1]);
        int port=Integer.parseInt(p[2]);
        if(!ip.isSiteLocalAddress() || port<1024 || port>65535)throw new IOException();
        return new InetSocketAddress(ip,port);
    }
}
