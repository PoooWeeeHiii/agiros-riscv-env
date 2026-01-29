$ErrorActionPreference = "Stop"

$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ImageName = if ($env:IMAGE_NAME) { $env:IMAGE_NAME } else { "qemu-riscv-env:latest" }
$Dockerfile = if ($env:DOCKERFILE) { $env:DOCKERFILE } else { Join-Path $RootDir "qemu_riscv.Dockerfile" }
$EntryPoint = Join-Path $RootDir "qemu_riscv_entrypoint.sh"

$OutputDir = if ($env:OUTPUT_DIR) { $env:OUTPUT_DIR } else { Join-Path $RootDir "qemu-riscv-env\output" }
$CacheDir = if ($env:CACHE_DIR) { $env:CACHE_DIR } else { Join-Path $RootDir "qemu-riscv-env\cache" }

New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null

if (-not (Test-Path $Dockerfile)) {
  Write-Error "Missing Dockerfile: $Dockerfile"
}
if (-not (Test-Path $EntryPoint)) {
  Write-Error "Missing entrypoint: $EntryPoint"
}

Write-Host "[INFO] Building Docker image: $ImageName"
docker build -t $ImageName -f $Dockerfile $RootDir

$RunArgs = @(
  "--rm", "-it",
  "-v", "$OutputDir:/output",
  "-v", "$CacheDir:/cache"
)

$EnvVars = @(
  "QEMU_VERSION","ROOTFS_KIND","OFFLINE","JOBS","USE_UBOOT","EXTRA_QEMU_ARGS","NO_RUN","RUN_ONLY","FORCE_REBUILD",
  "ROOTFS_DEV_OVERRIDE","USE_PREBUILT_FW",
  "OPENSBI_URL","UBOOT_URL","LINUX_URL","BUILDROOT_URL","UBUNTU_ROOTFS_URL","DEBIAN_ROOTFS_URL","DEBIAN_DQIB_URL"
)
foreach ($Var in $EnvVars) {
  $Val = [Environment]::GetEnvironmentVariable($Var)
  if ($Val) {
    $RunArgs += @("-e", "$Var=$Val")
  }
}

Write-Host "[INFO] Running container..."
docker run @RunArgs $ImageName
