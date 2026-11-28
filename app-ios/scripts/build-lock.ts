import { existsSync, mkdirSync, readFileSync, rmSync, statfsSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const reclaimWatermarkGB = 25;
const minimumFreeGB = 10;

function freeDiskGB(path: string) {
  const { bavail, bsize } = statfsSync(path);
  return (bavail * bsize) / 2 ** 30;
}

function assertDiskRoom(path: string) {
  let freeGB = freeDiskGB(path);
  if (freeGB < reclaimWatermarkGB) {
    const binary = join(homedir(), "bin/agent-t3-worktree");
    if (existsSync(binary)) {
      console.log(
        `Only ${freeGB.toFixed(1)} GB free (below ${reclaimWatermarkGB} GB); reclaiming idle caches…`,
      );
      Bun.spawnSync([binary, "reclaim", "--min-free-gb", String(reclaimWatermarkGB)], {
        cwd: path,
        stdin: "ignore",
        stdout: "inherit",
        stderr: "inherit",
      });
      freeGB = freeDiskGB(path);
    }
  }
  if (freeGB < minimumFreeGB)
    throw new Error(
      `Only ${freeGB.toFixed(1)} GB free; a build needs ${minimumFreeGB} GB. Free space and rerun.`,
    );
}

function alive(pid: number) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

export async function withBuildLock<T>(derivedData: string, build: () => Promise<T>): Promise<T> {
  const lock = join(derivedData, ".build-lock");
  mkdirSync(derivedData, { recursive: true });
  let waiting = false;
  while (true) {
    try {
      mkdirSync(lock);
      break;
    } catch {
      let holder = 0;
      try {
        holder = Number(readFileSync(join(lock, "pid"), "utf8"));
      } catch {}
      if (holder && !alive(holder)) {
        rmSync(lock, { recursive: true, force: true });
        continue;
      }
      if (!waiting) console.log("Waiting for another build in this DerivedData folder…");
      waiting = true;
      await Bun.sleep(250);
    }
  }
  writeFileSync(join(lock, "pid"), String(process.pid));
  try {
    assertDiskRoom(derivedData);
    return await build();
  } finally {
    rmSync(lock, { recursive: true, force: true });
  }
}
