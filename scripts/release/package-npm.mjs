#!/usr/bin/env node

import { execFileSync } from "node:child_process";
import {
  chmodSync,
  cpSync,
  readdirSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";

import {
  verifyWindowsNpmPayload,
  WINDOWS_NPM_PAYLOAD_ENTRIES,
} from "./windows-npm-integrity.mjs";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const repoRoot = path.resolve(__dirname, "..", "..");

const supportedPlatforms = [
  "darwin-arm64",
  "darwin-x64",
  "linux-x64",
  "windows-x64",
];

const usage = `Usage:
  node scripts/release/package-npm.mjs [--platform <platform>] <version> <release-assets-dir> <output-dir>

Package Verde release assets as npm packages. The root verde-app launcher is
always packaged. Without --platform, all platform packages are included.

Options:
  --platform <platform>  Package one platform plus the root launcher.
                         Supported: ${supportedPlatforms.join(", ")}
  -h, --help             Show this help.`;

function parseArgs(args) {
  let platform = null;
  let platformSeen = false;
  let help = false;
  const positional = [];

  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];

    if (arg === "-h" || arg === "--help") {
      help = true;
      continue;
    }

    if (arg === "--") {
      positional.push(...args.slice(i + 1));
      break;
    }

    if (arg === "--platform" || arg.startsWith("--platform=")) {
      if (platformSeen) {
        throw new Error("--platform may only be specified once");
      }
      platformSeen = true;
      platform = arg === "--platform" ? args[++i] : arg.slice("--platform=".length);
      if (!platform) {
        throw new Error("--platform requires a value");
      }
      continue;
    }

    if (arg.startsWith("-")) {
      throw new Error(`unknown option: ${arg}`);
    }

    positional.push(arg);
  }

  if (help) {
    return { help: true };
  }

  if (platform !== null && !supportedPlatforms.includes(platform)) {
    throw new Error(
      `unsupported platform: ${platform} (expected one of: ${supportedPlatforms.join(", ")})`,
    );
  }

  if (positional.length !== 3) {
    throw new Error("expected <version> <release-assets-dir> <output-dir>");
  }

  return {
    help: false,
    platform,
    rawVersion: positional[0],
    releaseAssetsDir: positional[1],
    outputDir: positional[2],
  };
}

let options;
try {
  options = parseArgs(process.argv.slice(2));
} catch (error) {
  console.error(`error: ${error.message}\n`);
  console.error(usage);
  process.exit(1);
}

if (options.help) {
  console.log(usage);
  process.exit(0);
}

const rawVersion = options.rawVersion;
const npmVersion = rawVersion.replace(/^v/, "");
const releaseAssetsDir = path.resolve(process.cwd(), options.releaseAssetsDir);
const outputDir = path.resolve(process.cwd(), options.outputDir);

const tempRoot = mkdtempSync(path.join(os.tmpdir(), "verde-npm-"));
const stagingRoot = path.join(tempRoot, "staging");
mkdirSync(stagingRoot, { recursive: true });
mkdirSync(outputDir, { recursive: true });

const platformPackages = [
  {
    platform: "darwin-arm64",
    name: "verde-app-darwin-arm64",
    templateDir: path.join(repoRoot, "packages", "npm", "verde-darwin-arm64"),
    archiveName: `verde-${rawVersion}-macos-arm64.zip`,
    copyFromExtracted(extractDir, destDir) {
      cpSync(path.join(extractDir, "Verde.app"), path.join(destDir, "Verde.app"), {
        recursive: true,
        force: true,
      });
      chmodSync(path.join(destDir, "Verde.app", "Contents", "MacOS", "verde"), 0o755);
    },
  },
  {
    platform: "darwin-x64",
    name: "verde-app-darwin-x64",
    templateDir: path.join(repoRoot, "packages", "npm", "verde-darwin-x64"),
    archiveName: `verde-${rawVersion}-macos-x86_64.zip`,
    copyFromExtracted(extractDir, destDir) {
      cpSync(path.join(extractDir, "Verde.app"), path.join(destDir, "Verde.app"), {
        recursive: true,
        force: true,
      });
      chmodSync(path.join(destDir, "Verde.app", "Contents", "MacOS", "verde"), 0o755);
    },
  },
  {
    platform: "linux-x64",
    name: "verde-app-linux-x64",
    templateDir: path.join(repoRoot, "packages", "npm", "verde-linux-x64"),
    archiveName: `verde-${rawVersion}-linux-x86_64.tar.gz`,
    copyFromExtracted(extractDir, destDir) {
      const extractedRoot = resolveSingleDirectory(extractDir);
      for (const entry of ["bin", "share", "install-local.sh", "README.md"]) {
        const source = path.join(extractedRoot, entry);
        if (!existsSync(source)) continue;
        cpSync(source, path.join(destDir, entry), {
          recursive: true,
          force: true,
        });
      }
      chmodSync(path.join(destDir, "bin", "verde"), 0o755);
    },
  },
  {
    platform: "windows-x64",
    name: "verde-app-windows-x64",
    templateDir: path.join(repoRoot, "packages", "npm", "verde-windows-x64"),
    archiveName: `verde-${rawVersion}-windows-x86_64.zip`,
    copyFromExtracted(extractDir, destDir) {
      const extractedRoot = resolveSingleDirectory(extractDir);
      for (const entry of WINDOWS_NPM_PAYLOAD_ENTRIES) {
        const source = path.join(extractedRoot, entry);
        if (!existsSync(source)) continue;
        cpSync(source, path.join(destDir, entry), {
          recursive: true,
          force: true,
        });
      }
    },
  },
];

function extractArchive(archivePath, destDir) {
  mkdirSync(destDir, { recursive: true });
  if (archivePath.endsWith(".zip")) {
    execFileSync(
      "python3",
      [
        "-c",
        [
          "import os, sys, zipfile",
          "with zipfile.ZipFile(sys.argv[1]) as zf:",
          "    zf.extractall(sys.argv[2])",
          "    for info in zf.infolist():",
          "        if info.is_dir(): continue",
          "        mode = (info.external_attr >> 16) & 0o777",
          "        if not mode: continue",
          "        target = os.path.join(sys.argv[2], info.filename)",
          "        if os.path.isfile(target) and not os.path.islink(target):",
          "            os.chmod(target, mode)",
        ].join("\n"),
        archivePath,
        destDir,
      ],
      { stdio: "inherit" },
    );
    return;
  }

  if (archivePath.endsWith(".tar.gz")) {
    execFileSync(
      "python3",
      [
        "-c",
        "import sys, tarfile; tarfile.open(sys.argv[1]).extractall(sys.argv[2])",
        archivePath,
        destDir,
      ],
      { stdio: "inherit" },
    );
    return;
  }

  throw new Error(`unsupported archive type: ${archivePath}`);
}

function resolveSingleDirectory(rootDir) {
  const entries = readdirSync(rootDir, { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .map((entry) => entry.name);

  if (entries.length !== 1) {
    throw new Error(`expected exactly one extracted directory in ${rootDir}, found ${entries.length}`);
  }

  return path.join(rootDir, entries[0]);
}

function rewritePackageJson(packageDir, updater) {
  const packageJsonPath = path.join(packageDir, "package.json");
  const packageJson = JSON.parse(readFileSync(packageJsonPath, "utf8"));
  updater(packageJson);
  writeFileSync(packageJsonPath, JSON.stringify(packageJson, null, 2) + "\n");
}

function fixupMacAppBundle(appDir) {
  execFileSync(
    "bash",
    [path.join(repoRoot, "scripts", "release", "fixup-macos-app.sh"), appDir],
    {
      stdio: "inherit",
    },
  );
}

function shellQuote(value) {
  return `'${String(value).replace(/'/g, `'\"'\"'`)}'`;
}

function packPackage(packageDir) {
  const tarballName = execFileSync(
    "bash",
    [
      "-lc",
      `npm pack ${shellQuote(packageDir)} --pack-destination ${shellQuote(outputDir)}`,
    ],
    {
      encoding: "utf8",
    },
  ).trim();
  return path.join(outputDir, tarballName);
}

const packedTarballs = [];
const selectedPlatformPackages = options.platform === null
  ? platformPackages
  : platformPackages.filter((pkg) => pkg.platform === options.platform);

for (const pkg of selectedPlatformPackages) {
  const archivePath = path.join(releaseAssetsDir, pkg.archiveName);
  if (!existsSync(archivePath)) {
    throw new Error(`missing release asset: ${archivePath}`);
  }

  const packageDir = path.join(stagingRoot, pkg.name.replace(/[\/@]/g, "_"));
  rmSync(packageDir, { recursive: true, force: true });
  cpSync(pkg.templateDir, packageDir, { recursive: true });

  const extractDir = path.join(tempRoot, "extract", pkg.name.replace(/[\/@]/g, "_"));
  rmSync(extractDir, { recursive: true, force: true });
  extractArchive(archivePath, extractDir);
  pkg.copyFromExtracted(extractDir, packageDir);
  if (pkg.name.includes("-darwin-")) {
    fixupMacAppBundle(path.join(packageDir, "Verde.app"));
  }
  rewritePackageJson(packageDir, (packageJson) => {
    packageJson.version = npmVersion;
  });
  if (pkg.name === "verde-app-windows-x64") {
    verifyWindowsNpmPayload(packageDir);
  }

  const tarballPath = packPackage(packageDir);
  packedTarballs.push({
    name: pkg.name,
    file: path.basename(tarballPath),
  });
}

const launcherDir = path.join(stagingRoot, "verde");
rmSync(launcherDir, { recursive: true, force: true });
cpSync(path.join(repoRoot, "packages", "npm", "verde"), launcherDir, { recursive: true });
chmodSync(path.join(launcherDir, "bin", "verde.js"), 0o755);
rewritePackageJson(launcherDir, (packageJson) => {
  packageJson.version = npmVersion;
  for (const dependencyName of Object.keys(packageJson.optionalDependencies ?? {})) {
    packageJson.optionalDependencies[dependencyName] = npmVersion;
  }
});
const launcherTarballPath = packPackage(launcherDir);
packedTarballs.push({
    name: "verde-app",
    file: path.basename(launcherTarballPath),
  });

writeFileSync(
  path.join(outputDir, "npm-packages.json"),
  JSON.stringify(
    {
      version: npmVersion,
      packages: packedTarballs,
    },
    null,
    2,
  ) + "\n",
);
