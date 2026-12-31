"""Return one existing iPhone for CI without waiting indefinitely on CoreSimulator."""
import json
import subprocess
import sys
import tempfile


def simulator_list():
    # Daemons launched on first use can inherit a pipe and keep a reader waiting
    # for EOF even when simctl itself has exited. Only wait for the process.
    with tempfile.TemporaryFile() as output:
        subprocess.run(["xcrun", "simctl", "list", "-j"], stdout=output, timeout=60, check=True)
        output.seek(0)
        return json.load(output)


def select_phone(inventory):
    phones = [device for runtime, devices in inventory["devices"].items()
              if ".iOS-" in runtime for device in devices
              if ".iPhone-" in device.get("deviceTypeIdentifier", "")
              and device.get("isAvailable", True) and device["state"] in ("Shutdown", "Booted")]
    if not phones:
        runtimes = [(r["name"], r.get("isAvailable")) for r in inventory.get("runtimes", [])]
        sys.exit(f"No available iPhone. Check Xcode iOS runtimes and devices. Runtimes: {runtimes}")
    return min(phones, key=lambda d: d["state"] != "Booted")["udid"]


if __name__ == "__main__":
    for attempt in range(2):
        print(f"Querying CoreSimulator (attempt {attempt + 1})", file=sys.stderr, flush=True)
        try:
            inventory = simulator_list()
            break
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as error:
            print(error, file=sys.stderr)
    else:
        sys.exit("CoreSimulator unavailable. Check the runner login session and Xcode setup.")
    print(select_phone(inventory))
