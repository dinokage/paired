// Runs on the phone (via app_process, as the adb shell user) next to the scrcpy server.
//
// Over Wi-Fi, carrying video inside adb is slow: adb waits for an acknowledgement after every packet, so each
// Wi-Fi hiccup stalls the picture. This relay lets the Mac connect straight to the phone over a normal TCP
// connection and passes the bytes through to the server's local socket, unchanged.
//
// Security: it only accepts connections that first send the one-time secret the Mac generated for this session,
// accepts at most the expected number of connections, and stops listening after 30 seconds. It exits when the
// mirroring session ends.
//
// Usage: app_process / PairedRelay <port> <secret> <localabstract name> <connections>
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.security.MessageDigest;

public final class PairedRelay {
    public static void main(String[] args) throws Exception {
        int port = Integer.parseInt(args[0]);
        byte[] secret = (args[1] + "\n").getBytes("UTF-8");
        String name = args[2];
        int expected = Integer.parseInt(args[3]);

        ServerSocket server = new ServerSocket();
        server.setReuseAddress(true);
        server.bind(new InetSocketAddress(port));
        server.setSoTimeout(30000);
        System.out.println("READY");
        System.out.flush();

        int accepted = 0;
        try {
            while (accepted < expected) {
                Socket s = server.accept();      // throws after 30 s without a connection
                try {
                    s.setTcpNoDelay(true);
                    s.setSoTimeout(5000);
                    byte[] got = new byte[secret.length];
                    InputStream in = s.getInputStream();
                    int n = 0;
                    while (n < got.length) {
                        int r = in.read(got, n, got.length - n);
                        if (r <= 0) break;
                        n += r;
                    }
                    if (n != got.length || !MessageDigest.isEqual(got, secret)) { s.close(); continue; }
                    s.setSoTimeout(0);
                    Object local = connectLocal(name);
                    InputStream li = (InputStream) local.getClass().getMethod("getInputStream").invoke(local);
                    OutputStream lo = (OutputStream) local.getClass().getMethod("getOutputStream").invoke(local);
                    pump(in, lo, s, local);
                    pump(li, s.getOutputStream(), s, local);
                    accepted++;
                } catch (Exception e) {
                    try { s.close(); } catch (Exception ignored) { }
                }
            }
        } finally {
            server.close();   // the pump threads keep the process alive until the session ends
        }
    }

    // android.net.LocalSocket through reflection, so this compiles without the Android SDK. The server may still be
    // starting, so retry for a few seconds.
    private static Object connectLocal(String name) throws Exception {
        Class<?> socketClass = Class.forName("android.net.LocalSocket");
        Class<?> addressClass = Class.forName("android.net.LocalSocketAddress");
        Class<?> namespaceClass = Class.forName("android.net.LocalSocketAddress$Namespace");
        Object abstractNs = null;
        for (Object c : namespaceClass.getEnumConstants()) if (c.toString().equals("ABSTRACT")) abstractNs = c;
        Object address = addressClass.getConstructor(String.class, namespaceClass).newInstance(name, abstractNs);
        Exception last = null;
        for (int i = 0; i < 100; i++) {
            Object socket = socketClass.getConstructor().newInstance();
            try {
                socketClass.getMethod("connect", addressClass).invoke(socket, address);
                return socket;
            } catch (Exception e) {
                last = e;
                Thread.sleep(50);
            }
        }
        throw last;
    }

    private static void pump(final InputStream in, final OutputStream out, final Socket tcp, final Object local) {
        Thread t = new Thread(new Runnable() {
            public void run() {
                byte[] buf = new byte[1 << 16];
                try {
                    int r;
                    while ((r = in.read(buf)) > 0) {
                        out.write(buf, 0, r);
                        out.flush();
                    }
                } catch (Exception ignored) {
                } finally {
                    try { tcp.close(); } catch (Exception ignored) { }
                    try { local.getClass().getMethod("close").invoke(local); } catch (Exception ignored) { }
                }
            }
        });
        t.start();
    }
}
