#!/usr/bin/env python3
"""编译，再把全部测试分成几份同时跑。编译不过就停，不拿旧的来跑。

用法：scripts/test.py [名字里带这个字的才跑]

量手感的测试大半时间在等真的时钟，挨个跑要三分钟，分开同时跑十来秒。
最后会对一遍数：列出来多少个，就得跑过多少个，少一个也算没过。自己说明白不跑的会单独列出来。
"""
import concurrent.futures as pool
import re
import subprocess
import sys
import time
from pathlib import Path

root = Path(__file__).resolve().parent.parent
plain = lambda s: re.sub(r"\x1b\[[0-9;]*m", "", s)
ask = lambda *a: subprocess.run(a, cwd=root, capture_output=True, text=True)

t0 = time.time()
built = ask("swift", "build", "--build-tests")
notes = sorted({l.split(" [#")[0] for l in plain(built.stdout + built.stderr).splitlines() if re.search(r"\.swift:\d+:\d+: (error|warning)", l)})
print("\n".join(notes[:20]), end="\n" if notes else "")
if built.returncode:
    sys.exit("编译不过")
t1 = time.time()

want = sys.argv[1] if len(sys.argv) > 1 else ""
names = [l for l in ask("swift", "test", "list", "--skip-build").stdout.split() if "/" in l and want in l]
folder = ask("swift", "build", "--show-bin-path").stdout.strip()
xctest = ask("xcrun", "-f", "xctest").stdout.strip()

# 量手感的各占一份；其余按目标分，慢的多分几份。
shares = [[n] for n in names if ".FeelTests/" in n]
for target, parts in [("CoreTests", 1), ("OperatorTests", 1), ("ShellTests", 4), ("BodyTests", 5),
                      ("PerceptionTests", 1), ("VoiceTests", 1), ("AppTests", 1)]:
    mine = [n for n in names if n.startswith(target + ".") and ".FeelTests/" not in n]
    shares += [mine[i::parts] for i in range(parts)]
shares = [s for s in shares if s]


def run(share):
    target = share[0].split(".")[0]
    try:
        r = subprocess.run([xctest, "-XCTest", ",".join(share), f"{folder}/{target}.xctest"], cwd=root,
                           capture_output=True, text=True, errors="replace", timeout=60)
        return share, r.returncode, plain(r.stdout + "\n" + r.stderr)
    except subprocess.TimeoutExpired as e:
        return share, -1, f"error: 一分钟还没跑完：{', '.join(share)[:200]}\n" + (e.stdout or b"").decode(errors="replace")


passed, bad, said, skipped = 0, False, [], []
with pool.ThreadPoolExecutor(len(shares) or 1) as p:
    for share, code, out in p.map(run, shares):
        skipped += re.findall(r"Test Case '-\[\S+ (\S+)\]' skipped", out)
        done = len(re.findall(r"Test Case '.*' (?:passed|skipped)", out))
        passed += done
        said += [l for l in out.splitlines() if re.match(r"(手感|让开|命令来回)：", l)]
        if code or done != len(share):
            bad = True
            lines = [l[:400] for l in out.splitlines() if re.search(r"error:|Fatal|Simultaneous|access.* started at", l)]
            print("\n".join(lines[:12]) or f"没跑全，退出码 {code}：{', '.join(share)[:300]}")
print("\n".join(sorted(said)))
if skipped:
    print("平时不跑的：" + "、".join(skipped))
print(f"{'没过' if bad or passed != len(names) else '全过'}：{passed}/{len(names)} 个，编译 {t1 - t0:.0f} 秒，测试 {time.time() - t1:.0f} 秒")
sys.exit(bad or passed != len(names))
