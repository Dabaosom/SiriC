import paramiko, time

HOST, PORT, USER, PWD = "192.168.1.4", 22, "mobile", "123"
JB = "/var/containers/Bundle/Application/.jbroot-B10876ADD7E26D3A"
c = paramiko.SSHClient()
c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
c.connect(HOST, port=PORT, username=USER, password=PWD,
          look_for_keys=False, allow_agent=False, timeout=10)

def run(cmd, t=120):
    si, so, se = c.exec_command(cmd, timeout=t)
    return so.read().decode("utf-8", "replace"), se.read().decode("utf-8", "replace")

run("echo 123 | sudo -S cp -f /var/jb/usr/lib/TweakInject/DSCatch.dylib %s/var/mobile/DSCatch.dylib 2>&1" % JB)
run("echo 123 | sudo -S chmod 755 %s/var/mobile/DSCatch.dylib 2>&1" % JB)
print(run("ls -l %s/var/mobile/DSCatch.dylib" % JB)[1].strip() or run("ls -l %s/var/mobile/DSCatch.dylib" % JB)[0].strip())

pid = run("launchctl list | grep -i springboard")[0].split()[0]
rc, out = run("echo 123 | sudo -S opainject %s /var/mobile/DSCatch.dylib 2>&1" % pid, 90)
print(out.replace("[sudo] password for mobile: ", "").strip()[:1200])
time.sleep(6)
print("=== sb ===", run("launchctl list | grep -i springboard")[1].strip())
for p in ["/var/mobile/Library/SiriBridge/dscatch.log",
          "%s/var/mobile/Library/SiriBridge/dscatch.log" % JB,
          "%s/var/mobile/Library/StageFix/dscatch.log" % JB,
          "%s/tmp/dscatch.log" % JB]:
    out, err = run("ls -l %s 2>&1" % p)
    print(out.strip())
    if out.startswith("-"):
        print("   >>> " + run("cat %s 2>&1" % p)[0].strip()[-2000:])
c.close()
