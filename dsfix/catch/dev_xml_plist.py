import paramiko, time

HOST, PORT, USER, PWD = "192.168.1.4", 22, "mobile", "123"
c = paramiko.SSHClient()
c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
c.connect(HOST, port=PORT, username=USER, password=PWD,
          look_for_keys=False, allow_agent=False, timeout=10)

XML = '''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Filter</key>
  <dict>
    <key>Bundles</key>
    <array>
      <string>com.apple.springboard</string>
    </array>
  </dict>
</dict>
</plist>
'''

def run(cmd, t=120):
    si, so, se = c.exec_command(cmd, timeout=t)
    return so.read().decode("utf-8", "replace"), se.read().decode("utf-8", "replace")

sftp = c.open_sftp()
with sftp.file("/var/mobile/DSCatch.plist", "w") as f:
    f.write(XML)
sftp.close()

print(run("echo 123 | sudo -S cp -f /var/mobile/DSCatch.plist /var/jb/usr/lib/TweakInject/DSCatch.plist 2>&1")[0])
print(run("ls -l /var/jb/usr/lib/TweakInject/DSCatch* 2>&1")[0].strip())

print("=== reload ===")
run("echo 123 | sudo -S sbreload 2>&1")
time.sleep(22)
print(run("launchctl list | grep -i springboard")[0].strip())

print("=== logs ===")
for p in ["/var/mobile/Library/SiriBridge/dscatch.log",
          "/var/mobile/Library/Caches/dscatch.log",
          "/var/mobile/Library/StageFix/dscatch.log",
          "/tmp/dscatch.log"]:
    out, err = run("ls -l %s 2>&1" % p)
    print(out.strip())
    if out.startswith("-"):
        print("   >>> " + run("cat %s 2>&1" % p)[0].strip()[-2000:])
c.close()
