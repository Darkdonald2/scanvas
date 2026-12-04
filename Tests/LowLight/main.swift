// Checks the "Too dark for good photos" rule (App/Sources/Capture/LowLight.swift, plan E3). Built and run by CI:
//   swiftc -O App/Sources/Capture/LowLight.swift Tests/LowLight/main.swift -o lowlight-test && ./lowlight-test

import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

check(LowLightGate.darkBelow == 150 && LowLightGate.clearAbove == 220, "thresholds are 150 and 220 lumens")

var gate = LowLightGate()
var t: TimeInterval = 100
check(!gate.update(1000, at: t) && !gate.dark, "a lit room is not dark")
t += 0.5
check(gate.update(100, at: t) && gate.dark, "below 150 turns dark on (and reports the change)")
t += 0.5
check(!gate.update(200, at: t) && gate.dark, "between 150 and 220 stays dark (hysteresis)")
t += 0.5
check(!gate.update(220, at: t) && gate.dark, "exactly 220 still dark")
t += 0.5
check(gate.update(221, at: t) && !gate.dark, "above 220 clears")
t += 0.5
check(!gate.update(160, at: t) && !gate.dark, "between the limits stays clear")
t += 0.5
check(!gate.update(150, at: t) && !gate.dark, "exactly 150 is not dark")

// At most twice a second: readings within half a second of the last one are ignored.
t += 0.5
check(gate.update(10, at: t) && gate.dark, "dark again")
check(!gate.update(5000, at: t + 0.2) && gate.dark, "a reading 0.2 s later is ignored")
check(!gate.update(5000, at: t + 0.49) && gate.dark, "a reading 0.49 s later is ignored")
check(gate.update(5000, at: t + 0.5) && !gate.dark, "a reading 0.5 s later counts")

// No estimate keeps the state; it still uses up the turn.
t += 1
check(gate.update(50, at: t) && gate.dark, "dark")
t += 0.5
check(!gate.update(nil, at: t) && gate.dark, "no estimate keeps dark")
t += 0.5
check(!gate.update(Double.nan, at: t) && gate.dark, "a non-number keeps dark")

gate.reset()
check(!gate.dark, "reset clears")
check(gate.update(50, at: t) && gate.dark, "after reset the next reading counts at once")

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All low-light checks passed")
