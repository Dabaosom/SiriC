import paramiko, time

HOST, PORT, USER, PWD = "192.168.1.4", 22, "mobile", "123"
c = paramiko.SSHClient()
c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
c.connect(HOST, port=PORT, username=USER, password=PWD,
          look_for_keys=False, allow_agent=False, timeout=10)

def run(cmd, t=120):
    si, so, se = c.exec_command(cmd, timeout=t)
    out = so.read().decode("utf-8", "replace")
    err = se.read().decode("utf-8", "replace")
    return so.channel.recv_exit_status(), out, err

print("=== autopatch targets ===")
for cmd in ["ls -l /usr/lib/DynamicPatches/ 2>&1",
            "ls -l /var/jb/usr/lib/DynamicPatches/ 2>&1",
            "ls -l /var/jb/usr/lib/TweakInject/DynamicStage.dylib.roothidepatch 2>&1"]:
    print(run(cmd)[1].strip())

print("=== create patch link ===")
print(run("echo 123 | sudo -S ln -sf /usr/lib/DynamicPatches/AutoPatches.dylib "
          "/var/jb/usr/lib/TweakInject/DSCatch.dylib.roothidepatch 2>&1")[1].replace("[sudo] password for mobile: ", "").strip())
print(run("ls -l /var/jb/usr/lib/TweakInject/DSCatch* 2>&1")[1].strip())

print("=== reload ===")
run("echo 123 | sudo -S sbreload 2>&1")
time.sleep(22)
print(run("launchctl list | grep -i springboard")[1].strip())

print("=== logs ===")
for p in ["/var/mobile/Library/SiriBridge/dscatch.log",
          "/var/mobile/Library/Caches/dscatch.log",
          "/var/mobile/Documents/dscatch.log",
          "/var/mobile/Library/StageFix/dscatch.log",
          "/tmp/dscatch.log"]:
    rc, out, err = run("ls -l %s 2>&1" % p)
    print(out.strip())
    if out.startswith("-"):
        print("   >>> " + run("cat %s 2>&1" % p)[1].strip()[-1500:])
c.close()
