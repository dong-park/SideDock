#!/usr/bin/env node
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";

const url = "https://github.com/dong-park/SideDock/releases/latest/download/SideDock.zip";
// 릴리스에 쓰는 인증서. 다른 인증서로 서명된 앱은 설치하지 않는다.
const requirement = '=identifier "com.dongpark.sidedock" and certificate leaf = H"58c831139c9f2c7fb715945ea9600e79fc7f7e32"';
const folder = join(homedir(), "Applications");
const target = join(folder, "SideDock.app");

const run = (command, ...args) => execFileSync(command, args, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
const stop = (message) => {
  console.error(message);
  process.exit(1);
};

if (process.platform !== "darwin") stop("SideDock은 macOS에서만 쓸 수 있어요.");
// Rosetta로 도는 Node도 Apple Silicon으로 알아본다.
if (spawnSync("sysctl", ["-n", "hw.optional.arm64"], { encoding: "utf8" }).stdout?.trim() !== "1") stop("SideDock은 Apple Silicon Mac에서만 쓸 수 있어요.");
const macos = run("sw_vers", "-productVersion");
if (parseInt(macos) < 26) stop(`SideDock은 macOS 26 이상에서 쓸 수 있어요. 지금은 ${macos}이에요.`);

mkdirSync(folder, { recursive: true });
// 마지막에 이름만 바꿔 넣을 수 있게 같은 디스크에서 푼다.
const work = mkdtempSync(join(folder, ".sidedock-"));
process.on("exit", () => rmSync(work, { recursive: true, force: true }));

console.log("SideDock을 내려받고 있어요.");
const response = await fetch(url).catch(() => null);
if (!response?.ok) stop(`SideDock을 내려받지 못했어요${response ? ` (${response.status})` : ""}. 인터넷 연결을 확인하고 다시 실행해 주세요.`);
const zip = join(work, "SideDock.zip");
writeFileSync(zip, Buffer.from(await response.arrayBuffer()));

const app = join(work, "SideDock.app");
try {
  run("ditto", "-x", "-k", zip, work);
  run("codesign", "--verify", "--strict", `-R${requirement}`, app);
} catch {
  stop("내려받은 앱의 서명이 맞지 않아 설치하지 않았어요. 잠시 뒤에 다시 실행해 주세요.");
}

// 정상 종료해야 숨겼던 Dock이 돌아온다.
const running = () => spawnSync("pgrep", ["-x", "-U", String(process.getuid()), "SideDock"]).status === 0;
if (running()) {
  spawnSync("pkill", ["-TERM", "-x", "-U", String(process.getuid()), "SideDock"]);
  for (let i = 0; i < 50 && running(); i++) await new Promise((done) => setTimeout(done, 100));
  if (running()) stop("켜져 있는 SideDock을 종료하지 못했어요. 직접 종료한 뒤 다시 실행해 주세요.");
}

const updating = existsSync(target);
if (updating) renameSync(target, join(work, "previous.app"));
renameSync(app, target);
const version = run("plutil", "-extract", "CFBundleShortVersionString", "raw", join(target, "Contents/Info.plist"));
run("open", "-g", target);

console.log(`SideDock ${version}을 ${updating ? "업데이트했어요" : "설치했어요"}. Cmd+클릭하면 커서 자리에 팔레트가 열려요.`);
if (!updating) console.log("메뉴 막대의 닥스훈트를 누르고 「손쉬운 사용 권한 켜기…」를 골라 주세요. 알림 점을 보고 클릭을 가로채는 데 필요해요.");
