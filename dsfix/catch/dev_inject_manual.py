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

print("=== injectors ===")
print(run("ls /var/jb/usr/bin/ /var/jb/usr/sbin/ 2>/dev/null | sort -u | head -60")[1].strip())
print("=== opainject ===")
print(run("ls -l /var/jb/usr/bin/opainject /usr/bin/opainject 2>&1")[1].strip())

pid = run("launchctl list | grep -i springboard")[1].split()[0]
print("SpringBoard pid", pid)

print("=== manual inject ===")
rc, out, err = run("echo 123 | sudo -S opainject %s /var/jb/usr/lib/TweakInject/DSCatch.dylib 2>&1" % pid, 90)
print(out.replace("[sudo] password for mobile: ", "").strip()[0:1200])
print("[rc]", rc)
time.sleep(6)

print("=== springboard after ===")
print(run("launchctl list | grep -i springboard")[1].strip())
print("=== logs ===")
for p in ["/var/mobile/Library/SiriBridge/dscatch.log",
          "/var/mobile/Library/Caches/dscatch.log",
          "/var/mobile/Library/StageFix/dscatch.log"]:
    rc, out, err = run("ls -l %s 2>&1" % p)
    print(out.strip())
    if out.startswith("-"):
        print("   >>> " + run("cat %s 2>&1" % p)[1].strip()[-2000:])
c.close()
