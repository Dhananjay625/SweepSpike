import Foundation

var gate = SavedRepairAlignment()
gate.observe(normal: true, hasRestoredAnchor: false)
precondition(!gate.isAligned, "A queued normal frame from the old session must not unlock capture")
gate.observe(normal: false, hasRestoredAnchor: false)
precondition(!gate.isAligned)
gate.observe(normal: false, hasRestoredAnchor: true)
precondition(!gate.isAligned, "A map anchor alone cannot unlock limited tracking")
gate.observe(normal: true, hasRestoredAnchor: true)
precondition(gate.isAligned)
gate = SavedRepairAlignment()
gate.observe(normal: true, hasRestoredAnchor: true)
precondition(gate.isAligned, "A restored map with normal tracking must work even if no relocalizing frame was delivered")
gate = SavedRepairAlignment()
precondition(!gate.isAligned, "Each restoration needs its own anchor confirmation")

precondition(!TrackingCondition.normal.invalidatesRepair)
precondition(!TrackingCondition.degraded.invalidatesRepair,
    "A fast turn or blank ceiling must pause capture, not end the repair")
precondition(TrackingCondition.reestablishing.invalidatesRepair,
    "Relocalising or re-initialising can move the world origin")
print("PASS: saved continuation requires normal tracking plus its unique restored-map anchor, without depending on an intermediate callback; only re-established tracking ends a repair.")
