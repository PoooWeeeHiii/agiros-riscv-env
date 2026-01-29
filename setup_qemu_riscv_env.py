#!/usr/bin/env python3
"""
One-click QEMU RISC-V environment setup.
Supports Linux/macOS/Windows (native + WSL).
"""
from __future__ import annotations

import argparse
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import textwrap
import urllib.request
import zipfile
from pathlib import Path


QEMU_OPTIONS = [
    ("system", "Use OS package manager (fast, best for dev machines)"),
    ("9.0.2", "Latest stable, good for new kernel features"),
    ("8.2.5", "Stable, good compatibility with most tutorials"),
    ("7.2.0", "Older, for legacy guest compatibility"),
]

ROOTFS_OPTIONS = [
    ("ubuntu", "Ubuntu (prebuilt RISC-V QEMU image, most common)"),
    ("debian", "Debian (prebuilt RISC-V qcow2 image)"),
    ("buildroot", "Buildroot (build from source, minimal rootfs)"),
]

DEFAULT_URLS = {
    "opensbi": os.environ.get(
        "OPENSBI_URL",
        "https://github.com/riscv-software-src/opensbi/archive/refs/tags/v1.4.tar.gz",
    ),
    "uboot": os.environ.get(
        "UBOOT_URL",
        "https://github.com/u-boot/u-boot/archive/refs/tags/v2024.01.tar.gz",
    ),
    "linux": os.environ.get(
        "LINUX_URL",
        "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.30.tar.xz",
    ),
    "buildroot": os.environ.get(
        "BUILDROOT_URL",
        "https://buildroot.org/downloads/buildroot-2024.02.tar.gz",
    ),
    "ubuntu": os.environ.get(
        "UBUNTU_ROOTFS_URL",
        "https://cdimage.ubuntu.com/releases/24.04/release/ubuntu-24.04-preinstalled-server-riscv64+qemu.img.xz",
    ),
    "debian": os.environ.get(
        "DEBIAN_ROOTFS_URL",
        "https://cdimage.debian.org/cdimage/ports/latest/riscv64/cloud/debian-12-genericcloud-riscv64.qcow2",
    ),
}


def log(msg: str) -> None:
    print(f"[INFO] {msg}")


def warn(msg: str) -> None:
    print(f"[WARN] {msg}", file=sys.stderr)


def err(msg: str) -> None:
    print(f"[ERR ] {msg}", file=sys.stderr)


def run(cmd: list[str], cwd: Path | None = None, env: dict[str, str] | None = None) -> None:
    shown = " ".join(cmd)
    log(f"$ {shown}")
    subprocess.run(cmd, cwd=str(cwd) if cwd else None, check=True, env=env)


def detect_os() -> tuple[str, str]:
    system = platform.system().lower()
    arch = platform.machine().lower()
    if system == "linux":
        if "microsoft" in platform.release().lower() or os.environ.get("WSL_DISTRO_NAME"):
            return ("wsl", arch)
        return ("linux", arch)
    if system == "darwin":
        return ("macos", arch)
    if system == "windows":
        return ("windows", arch)
    return ("other", arch)


def choose_from_list(title: str, options: list[tuple[str, str]], default: str, no_prompt: bool) -> str:
    if no_prompt:
        return default
    print(f"\n{title}")
    for idx, (key, desc) in enumerate(options, start=1):
        print(f"  {idx}. {key} - {desc}")
    raw = input(f"Select [default={default}]: ").strip()
    if not raw:
        return default
    if raw.isdigit():
        idx = int(raw) - 1
        if 0 <= idx < len(options):
            return options[idx][0]
    return raw


def fetch(url: str, dest: Path, offline: bool) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists():
        log(f"Using cached: {dest}")
        return dest
    if offline:
        raise RuntimeError(f"Offline mode: missing {dest}")
    log(f"Downloading: {url}")
    try:
        with urllib.request.urlopen(url) as resp, open(dest, "wb") as fh:
            fh.write(resp.read())
        return dest
    except Exception as exc:
        warn(f"urllib failed ({exc}); trying curl/wget fallback.")
        if shutil.which("curl"):
            run(["curl", "-L", "-o", str(dest), url])
            return dest
        if shutil.which("wget"):
            run(["wget", "-O", str(dest), url])
            return dest
        raise
    return dest


def extract(archive: Path, out_dir: Path) -> Path:
    out_dir.mkdir(parents=True, exist_ok=True)
    if archive.suffix in (".zip",):
        with zipfile.ZipFile(archive, "r") as zf:
            zf.extractall(out_dir)
    else:
        if shutil.which("tar"):
            run(["tar", "-xf", str(archive), "-C", str(out_dir)])
            return out_dir

        def _tar_filter(member: tarfile.TarInfo) -> tarfile.TarInfo | None:
            if member.issym() or member.islnk():
                if os.path.isabs(member.linkname):
                    warn(f"Skipping absolute symlink: {member.name} -> {member.linkname}")
                    return None
            return member

        with tarfile.open(archive, "r:*") as tf:
            try:
                tf.extractall(out_dir, filter=_tar_filter)
            except TypeError:
                tf.extractall(out_dir)
    return out_dir


def ensure_linux_deps(need_qemu: bool) -> None:
    if shutil.which("yum") or shutil.which("dnf"):
        mgr = "dnf" if shutil.which("dnf") else "yum"
        run(["sudo", mgr, "-y", "groupinstall", "Development Tools"])
        pkgs = [
             "git", "curl", "wget", "python3", "python3-pip",
             "bison", "flex", "gmp-devel", "mpfr-devel", "libmpc-devel",
             "texinfo", "ncurses-devel", "openssl-devel", "bc", "perl",
             "dtc", "glib2-devel", "pixman-devel", "zlib-devel",
        ]
        if need_qemu:
            pkgs.append("qemu-system-riscv")
        run(["sudo", mgr, "-y", "install"] + pkgs)
        run(["sudo", mgr, "-y", "install", "riscv64-linux-gnu-gcc", "riscv64-linux-gnu-binutils"])
        return
    if shutil.which("apt"):
        run(["sudo", "apt", "update"])
        pkgs = [
             "build-essential", "git", "curl", "wget", "python3", "python3-pip",
             "bison", "flex", "libgmp-dev", "libmpfr-dev", "libmpc-dev",
             "texinfo", "libncurses-dev", "libssl-dev", "bc", "perl",
             "device-tree-compiler", "libglib2.0-dev", "libpixman-1-dev", "zlib1g-dev",
             "gcc-riscv64-linux-gnu", "binutils-riscv64-linux-gnu",
        ]
        if need_qemu:
            pkgs.append("qemu-system-riscv")
        run(["sudo", "apt", "install", "-y"] + pkgs)
        return
    raise RuntimeError("Unsupported Linux package manager (need yum/dnf/apt).")


def ensure_macos_deps(need_qemu: bool) -> None:
    if not shutil.which("brew"):
        raise RuntimeError("Homebrew is required on macOS.")
    run(["brew", "update"])
    pkgs = [
        "git", "wget", "curl", "python", "pkg-config",
        "glib", "pixman", "ninja", "meson",
        "dtc", "gmp", "mpfr", "libmpc",
    ]
    if need_qemu:
        pkgs.append("qemu")
    run(["brew", "install"] + pkgs)

    if shutil.which("riscv64-linux-gnu-gcc") or shutil.which("riscv64-unknown-linux-gnu-gcc"):
        return

    # Try official RISC-V tap first.
    run(["brew", "tap", "riscv-software-src/riscv"])
    try:
        run(["brew", "install", "riscv-gnu-toolchain"])
        return
    except subprocess.CalledProcessError:
        warn("brew riscv-gnu-toolchain not available; trying riscv64-elf-gcc.")

    # Fallback toolchain (may require --use-llvm for kernel build).
    run(["brew", "install", "riscv64-elf-gcc"])


def ensure_windows_deps(prefix: Path, need_qemu: bool) -> Path:
    if not shutil.which("winget"):
        raise RuntimeError("winget is required on Windows native.")
    msys_root = Path("C:/msys64")
    if not msys_root.exists():
        run(["winget", "install", "--id", "MSYS2.MSYS2", "-e", "--silent"])
    if need_qemu:
        run(["winget", "install", "--id", "QEMU.QEMU", "-e", "--silent"])
    bash = msys_root / "usr" / "bin" / "bash.exe"
    if not bash.exists():
        raise RuntimeError("MSYS2 bash not found after installation.")
    # Base build tools
    run([str(bash), "-lc", "pacman -S --needed --noconfirm base-devel git make gcc "
                           "bison flex gmp mpfr libmpc texinfo "
                           "perl bc dtc wget curl tar xz"])
    # Build toolchain (linux-gnu) from source (slow but reliable)
    toolchain_dir = prefix / "toolchain" / "riscv-gnu-toolchain"
    toolchain_dir.parent.mkdir(parents=True, exist_ok=True)
    if not toolchain_dir.exists():
        run([str(bash), "-lc",
             f"cd /c{str(toolchain_dir.parent).replace(':', '')} && "
             "git clone https://github.com/riscv-collab/riscv-gnu-toolchain.git"])
    run([str(bash), "-lc",
         f"cd /c{str(toolchain_dir).replace(':', '')} && "
         "./configure --prefix=/c/riscv-toolchain --with-arch=rv64gc --with-abi=lp64d && "
         "make linux -j"])
    return Path("C:/riscv-toolchain")


def ensure_python_distlib(offline: bool) -> None:
    try:
        import distlib  # type: ignore
        return
    except Exception:
        if offline:
            raise RuntimeError("Offline mode: missing Python distlib module.")
    run([sys.executable, "-m", "pip", "install", "--user", "--upgrade", "pip", "setuptools", "wheel", "distlib"])


def find_cross_compile(prefix: Path) -> str:
    candidates = [
        "riscv64-linux-gnu-",
        "riscv64-unknown-linux-gnu-",
        "riscv64-unknown-elf-",
    ]
    for c in candidates:
        if shutil.which(f"{c}gcc"):
            return c
    # Check prefix/toolchain
    toolchain_bin = prefix / "toolchain" / "bin"
    if toolchain_bin.exists():
        os.environ["PATH"] = f"{toolchain_bin}{os.pathsep}{os.environ.get('PATH','')}"
        for c in candidates:
            if shutil.which(f"{c}gcc"):
                return c
    # Windows toolchain default
    win_toolchain = Path("C:/riscv-toolchain/bin")
    if win_toolchain.exists():
        os.environ["PATH"] = f"{win_toolchain}{os.pathsep}{os.environ.get('PATH','')}"
        for c in candidates:
            if shutil.which(f"{c}gcc"):
                return c
    raise RuntimeError("RISC-V cross compiler not found.")


def build_opensbi(src: Path, cross: str) -> Path:
    run(["make", f"CROSS_COMPILE={cross}", "PLATFORM=generic"], cwd=src)
    fw = src / "build" / "platform" / "generic" / "firmware" / "fw_dynamic.bin"
    if not fw.exists():
        raise RuntimeError("OpenSBI firmware not found.")
    return fw


def build_uboot(src: Path, cross: str) -> Path:
    run(["make", f"CROSS_COMPILE={cross}", "qemu-riscv64_defconfig"], cwd=src)
    run(["make", f"CROSS_COMPILE={cross}", "-j"], cwd=src)
    uboot = src / "u-boot.bin"
    if not uboot.exists():
        raise RuntimeError("U-Boot binary not found.")
    return uboot


def build_kernel(src: Path, cross: str, use_llvm: bool) -> Path:
    env = os.environ.copy()
    if use_llvm:
        env["LLVM"] = "1"
        env["LLVM_IAS"] = "1"
    run(["make", "ARCH=riscv", f"CROSS_COMPILE={cross}", "defconfig"], cwd=src, env=env)
    run(["make", "ARCH=riscv", f"CROSS_COMPILE={cross}", "-j"], cwd=src, env=env)
    image = src / "arch" / "riscv" / "boot" / "Image"
    if not image.exists():
        raise RuntimeError("Kernel Image not found.")
    return image


def prepare_rootfs(rootfs_kind: str, cache: Path, out_dir: Path, offline: bool) -> tuple[Path, str]:
    url = DEFAULT_URLS[rootfs_kind]
    name = url.split("/")[-1]
    archive = fetch(url, cache / name, offline)
    out_dir.mkdir(parents=True, exist_ok=True)
    if rootfs_kind == "ubuntu":
        out_img = out_dir / "ubuntu-riscv64.img"
        if out_img.exists():
            return (out_img, "raw")
        if archive.suffixes[-1] == ".xz":
            run(["python3", "-c", "import lzma,sys;open(sys.argv[2],'wb').write(lzma.open(sys.argv[1],'rb').read())",
                 str(archive), str(out_img)])
        else:
            shutil.copy2(archive, out_img)
        return (out_img, "raw")
    if rootfs_kind == "debian":
        out_img = out_dir / "debian-riscv64.qcow2"
        if out_img.exists():
            return (out_img, "qcow2")
        shutil.copy2(archive, out_img)
        return (out_img, "qcow2")
    # buildroot
    src_dir = out_dir / "buildroot"
    if not src_dir.exists():
        extract(archive, out_dir)
        extracted = next(out_dir.glob("buildroot-*"))
        extracted.rename(src_dir)
    run(["make", "qemu_riscv64_virt_defconfig"], cwd=src_dir)
    run(["make", "-j"], cwd=src_dir)
    rootfs = src_dir / "output" / "images" / "rootfs.ext4"
    if not rootfs.exists():
        raise RuntimeError("Buildroot rootfs.ext4 not found.")
    return (rootfs, "raw")


def build_qemu(version: str, cache: Path, src_root: Path, prefix: Path, offline: bool) -> Path:
    if version == "system":
        return Path("qemu-system-riscv64")
    url = f"https://download.qemu.org/qemu-{version}.tar.xz"
    archive = fetch(url, cache / f"qemu-{version}.tar.xz", offline)
    extract(archive, src_root)
    src = src_root / f"qemu-{version}"
    build_dir = src_root / f"qemu-{version}-build"
    build_dir.mkdir(parents=True, exist_ok=True)
    run([str(src / "configure"), "--target-list=riscv64-softmmu",
         f"--prefix={prefix / 'qemu' / version}"], cwd=build_dir)
    run(["make", "-j"], cwd=build_dir)
    run(["make", "install"], cwd=build_dir)
    qemu_bin = prefix / "qemu" / version / "bin" / "qemu-system-riscv64"
    if not qemu_bin.exists():
        raise RuntimeError("QEMU binary not found after build.")
    return qemu_bin


def write_run_scripts(
    out_dir: Path,
    fw: Path,
    uboot: Path,
    kernel: Path,
    rootfs: Path,
    rootfs_fmt: str,
    qemu_bin: Path,
) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    sh_path = out_dir / "run-qemu.sh"
    ps_path = out_dir / "run-qemu.ps1"
    qemu_cmd = (
        f"\"{qemu_bin}\" -machine virt -m 4G -smp 4 -nographic "
        f"-bios \"{fw}\" "
        f"-kernel \"{kernel}\" "
        f"-append \"root=/dev/vda1 rw console=ttyS0\" "
        f"-drive file=\"{rootfs}\",format={rootfs_fmt},if=virtio "
        f"-device virtio-net-device,netdev=net0 -netdev user,id=net0"
    )
    sh_path.write_text(
        "#!/usr/bin/env bash\nset -e\n"
        "# Direct Linux boot (OpenSBI + Linux Image)\n"
        + qemu_cmd
        + "\n\n"
        "# U-Boot boot (OpenSBI + U-Boot)\n"
        f"\"{qemu_bin}\" -machine virt -m 4G -smp 4 -nographic "
        f"-bios \"{fw}\" -kernel \"{uboot}\" "
        f"-drive file=\"{rootfs}\",format={rootfs_fmt},if=virtio "
        f"-device virtio-net-device,netdev=net0 -netdev user,id=net0\n",
        encoding="utf-8",
    )
    ps_path.write_text(
        "$ErrorActionPreference='Stop'\n" + qemu_cmd + "\n",
        encoding="utf-8",
    )
    os.chmod(sh_path, 0o755)


def main() -> int:
    ap = argparse.ArgumentParser(
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description="One-click QEMU RISC-V environment setup",
    )
    ap.add_argument("--prefix", default=str(Path.cwd() / "qemu-riscv-env"))
    ap.add_argument("--cache-dir", default="")
    ap.add_argument("--offline", action="store_true")
    ap.add_argument("--qemu-version", default="")
    ap.add_argument("--rootfs", default="")
    ap.add_argument("--no-prompt", action="store_true")
    ap.add_argument("--skip-install", action="store_true")
    ap.add_argument("--use-llvm", action="store_true", help="use LLVM for kernel build")
    args = ap.parse_args()

    os_name, arch = detect_os()
    log(f"Detected OS: {os_name}, arch: {arch}")

    prefix = Path(args.prefix).expanduser().resolve()
    cache = Path(args.cache_dir).expanduser().resolve() if args.cache_dir else prefix / "cache"
    src_root = prefix / "src"
    out_dir = prefix / "output"
    prefix.mkdir(parents=True, exist_ok=True)

    qemu_version = args.qemu_version or os.environ.get("QEMU_VERSION", "") or choose_from_list(
        "Select QEMU version:", QEMU_OPTIONS, default="8.2.5", no_prompt=args.no_prompt
    )
    rootfs_kind = args.rootfs or os.environ.get("ROOTFS_KIND", "") or choose_from_list(
        "Select rootfs:", ROOTFS_OPTIONS, default="ubuntu", no_prompt=args.no_prompt
    )
    need_qemu = qemu_version == "system"

    if not args.skip_install:
        if os_name in ("linux", "wsl"):
            ensure_linux_deps(need_qemu)
        elif os_name == "macos":
            ensure_macos_deps(need_qemu)
        elif os_name == "windows":
            ensure_windows_deps(prefix, need_qemu)
        else:
            raise RuntimeError("Unsupported OS.")

    ensure_python_distlib(args.offline)

    cross = find_cross_compile(prefix)
    log(f"Using CROSS_COMPILE={cross}")

    # QEMU
    qemu_bin = build_qemu(qemu_version, cache, src_root, prefix, args.offline)
    log(f"QEMU binary: {qemu_bin}")

    # OpenSBI
    opensbi_archive = fetch(DEFAULT_URLS["opensbi"], cache / "opensbi.tar.gz", args.offline)
    extract(opensbi_archive, src_root)
    opensbi_src = next(src_root.glob("opensbi-*"))
    fw = build_opensbi(opensbi_src, cross)

    # U-Boot
    uboot_archive = fetch(DEFAULT_URLS["uboot"], cache / "uboot.tar.gz", args.offline)
    extract(uboot_archive, src_root)
    uboot_src = next(src_root.glob("u-boot-*"))
    uboot = build_uboot(uboot_src, cross)

    # Linux kernel
    linux_archive = fetch(DEFAULT_URLS["linux"], cache / "linux.tar.xz", args.offline)
    extract(linux_archive, src_root)
    linux_src = next(src_root.glob("linux-*"))
    kernel = build_kernel(linux_src, cross, args.use_llvm)

    # Rootfs
    rootfs, rootfs_fmt = prepare_rootfs(rootfs_kind, cache, out_dir, args.offline)

    write_run_scripts(out_dir, fw, uboot, kernel, rootfs, rootfs_fmt, qemu_bin)
    log(f"Done. Run script: {out_dir / 'run-qemu.sh'}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        err(str(exc))
        sys.exit(1)
