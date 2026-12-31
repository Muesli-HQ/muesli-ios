"""Return one existing iPhone for CI without waiting indefinitely on CoreSimulator."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def preflight():
    # SDKs shown by xcodebuild -showsdks do not establish that an iOS runtime is installed.
    volumes = Path("/Library/Developer/CoreSimulator/Volumes")
    if volumes.is_dir():
        print("Mounted simulator runtimes:", sorted(v.name for v in volumes.iterdir()), file=sys.stderr)
    gui = subprocess.run(["launchctl", "print", f"gui/{os.getuid()}"], stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, timeout=10)
    print("Runner has GUI session:", gui.returncode == 0, file=sys.stderr)
    try:
        result = subprocess.run(["xcodebuild", "-checkFirstLaunchStatus"], stdout=sys.stderr, timeout=20)
        if result.returncode:
            print("Xcode first-launch setup is incomplete for this toolchain", file=sys.stderr)
    except subprocess.TimeoutExpired:
        print("Xcode first-launch check timed out", file=sys.stderr)


def simulator_list():
    # Daemons launched on first use can inherit a pipe and keep a reader waiting
    # for EOF even when simctl itself has exited. Only wait for the process.
    with tempfile.TemporaryFile() as output:
        subprocess.run(["xcrun", "simctl", "list", "devices", "available", "-j"], stdout=output, timeout=60, check=True)
        output.seek(0)
        return json.load(output)


def select_phone(inventory):
    phones = [device for runtime, devices in inventory["devices"].items()
              if ".iOS-" in runtime for device in devices
              if ".iPhone-" in device.get("deviceTypeIdentifier", "")
              and device.get("isAvailable", True) and device["state"] in ("Shutdown", "Booted")]
    if not phones:
        runtimes = list(inventory["devices"])
        sys.exit(f"No available iPhone. Check Xcode iOS runtimes and devices. Runtimes: {runtimes}")
    # Settings tests exercise the Action Button. Prefer a known supported
    # device even if Xcode lists newer, unrecognized hardware first.
    supported = {"iPhone-17", "iPhone-17-Pro", "iPhone-17-Pro-Max", "iPhone-17e",
                 "iPhone-Air", "iPhone-16", "iPhone-16-Plus", "iPhone-16-Pro",
                 "iPhone-16-Pro-Max", "iPhone-16e", "iPhone-15-Pro", "iPhone-15-Pro-Max"}
    def priority(device):
        model = device["deviceTypeIdentifier"].rsplit(".", 1)[-1]
        return model not in supported, device["state"] != "Booted"

    return min(phones, key=priority)["udid"]


if __name__ == "__main__":
    preflight()
    for attempt in range(2):
        print(f"Querying CoreSimulator (attempt {attempt + 1})", file=sys.stderr, flush=True)
        try:
            inventory = simulator_list()
            break
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as error:
            print(error, file=sys.stderr)
            # Report service state without printing process arguments or the runner environment.
            services = subprocess.run(["ps", "-axo", "state=,comm="], capture_output=True, text=True, timeout=10)
            for line in services.stdout.splitlines():
                if line.endswith(("/CoreSimulatorService", "/com.apple.CoreSimulator.CoreSimulatorService",
                                  "/simdiskimaged", "/CoreSimulatorBridge")):
                    print(line.strip(), file=sys.stderr)
    else:
        sys.exit("CoreSimulator unavailable. Check the runner login session and Xcode setup.")
    print(select_phone(inventory))
