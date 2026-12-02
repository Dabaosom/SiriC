import paramiko, time

HOST, PORT, USER, PWD = "192.168.1.4", 22, "mobile", "123"
LOCAL = r"C:\Users\Administrator\Doubao\chats\2026-12-02\dscatch_build\dscatch-deb\com.doubao.dscatch_1.0.0_iphoneos-arm64e.deb"
REMOTE = "/var/mobile/dscatch.deb"

c = paramiko.SSHClient()
c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
c.connect(HOST, port=PORT, username=USER, password=PWD,
          look_for_keys=False, allow_agent=False, timeout=10)

sftp = c.open_sftp()
sftp.put(LOCAL, REMOTE)
print("uploaded", sftp.stat(REMOTE).st_size)
sftp.close()

def run(cmd, t=120):
    si, so, se = c.exec_command(cmd, timeout=t)
    out = so.read().decode("utf-8", "replace")
    err = se.read().decode("utf-8", "replace")
    return so.channel.recv_exit_status(), out, err

print("=== contents ===")
print(run("dpkg-deb -c " + REMOTE)[1])

print("=== install ===")
rc, out, err = run("echo 123 | sudo -S dpkg -i " + REMOTE + " 2>&1")
print(out, err, "[rc]", rc)

print("=== installed files ===")
for p in ["/var/jb/usr/lib/TweakInject/DSCatch.dylib",
          "/var/jb/usr/lib/TweakInject/DSCatch.plist",
          "/var/jb/usr/lib/TweakInject/DSCatch.dylib.roothidepatch"]:
    print(p, run("ls -l %s 2>&1" % p)[1].strip())

print("=== dpkg -l ===")
print(run("dpkg -l | grep -i dscatch")[1])
c.close()
