import paramiko, sys, time

HOST, PORT, USER, PWD = "192.168.1.4", 22, "mobile", "123"
LOCAL = sys.argv[1]
REMOTE = "/var/mobile/dscatch.deb"

c = paramiko.SSHClient()
c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
c.connect(HOST, port=PORT, username=USER, password=PWD,
          look_for_keys=False, allow_agent=False, timeout=10)

def run(cmd, t=120):
    si, so, se = c.exec_command(cmd, timeout=t)
    out = so.read().decode("utf-8", "replace")
    err = se.read().decode("utf-8", "replace")
    return so.channel.recv_exit_status(), out, err

sftp = c.open_sftp()
sftp.put(LOCAL, REMOTE)
sftp.close()

rc, out, err = run("echo 123 | sudo -S dpkg -i " + REMOTE + " 2>&1")
print("=== dpkg ===")
print(out.replace("[sudo] password for mobile: ", "").strip()[-800:])

print("=== reload ===")
print(run("echo 123 | sudo -S sbreload 2>&1")[1].replace("[sudo] password for mobile: ", "").strip())
time.sleep(20)

print("=== springboard ===")
print(run("echo 123 | sudo -S launchctl list 2>/dev/null")[1] if False else "")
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
        print("   >>> " + run("cat %s 2>&1" % p)[1].strip()[-2000:])
c.close()
