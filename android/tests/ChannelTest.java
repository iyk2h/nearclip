package dev.nearclip.phone;

import java.io.*;
import java.util.*;
import javax.crypto.AEADBadTagException;

final class ChannelTest {
    static DataInputStream stream(byte[] data) {
        return new DataInputStream(new ByteArrayInputStream(data));
    }
    static Channel session(byte[] proof) throws Exception {
        byte[] secret = new byte[32], challenge = new byte[32];
        for(int i=0;i<32;i++){ secret[i]=(byte)i; challenge[i]=(byte)(32+i); }
        var result = new ByteArrayOutputStream();
        var channel = new Channel(secret,stream(challenge),result);
        if(!Arrays.equals(proof,result.toByteArray())) throw new AssertionError("proof");
        return channel;
    }
    public static void main(String[] args) throws Exception {
        byte[] proof = System.in.readNBytes(32), frames = System.in.readAllBytes();
        var channel = session(proof);
        var input = stream(frames);
        for(String event:List.of("ready","enter","move 17 -4","down","move -1 7","up","scroll 16","hscroll -12","back","nav home","nav recents","text 7ZWc","text 6riA","delete","return","newline","edit selectAll","key left","key sright","key wdel","key lhome","key wright","exit","ping","enter","exit"))
            if(!channel.read(input).equals(event)) throw new AssertionError(event);
        var korean = new StringBuilder();
        var repeat = session(proof);
        var copy = stream(frames);
        while (copy.available() > 0) {
            String command = repeat.read(copy);
            if (command.startsWith("text ")) korean.append(new String(Base64.getDecoder().decode(command.substring(5)), java.nio.charset.StandardCharsets.UTF_8));
        }
        if (!"한글".contentEquals(korean)) throw new AssertionError("Hangul");
        try { channel.read(stream(frames)); throw new AssertionError("replay"); }
        catch(AEADBadTagException expected) {}
        frames[4]^=1;
        try { session(proof).read(stream(frames)); throw new AssertionError("tamper"); }
        catch(AEADBadTagException expected) {}
        String suffix="|12345|"+Base64.getEncoder().encodeToString(proof);
        Channel.address("NC1|192.168.1.4"+suffix);
        for(String bad:List.of("NC1|127.0.0.1"+suffix,"NC1|example.org"+suffix,"NC1|192.168.1.4|12345|AA==")){
            try { Channel.address(bad); throw new AssertionError("bad invite"); }
            catch(IOException expected) {}
        }
        System.out.println("Swift to Android channel, replay, integrity and invitation checks passed");
    }
}
