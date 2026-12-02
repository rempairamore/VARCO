# The Swift sources of the three programs VARCO consists of. Build.command and
# Tests/check.sh both read this file from the project root, so what the gate compiles
# is what the package contains. A new file under Sources/ is picked up by itself.

# The app. It compiles the policy of the service and the companion-file code of
# vpn-launch too, to check a configuration the way a Connect will.
app_sources=(Sources/*.swift Service/Policy.swift Service/Companions.swift)

# vpn-launch, the XPC client inside the app bundle.
client_sources=(Service/Protocol.swift Service/Companions.swift Service/Client/Launch.swift Service/Client/main.swift)

# varco-service, the root LaunchDaemon. Two more files are generated for it:
# ClientRequirement.swift (the code hash of vpn-launch) and ServiceVersion.swift.
service_sources=(Service/Protocol.swift Service/Policy.swift Service/Credentials.swift Service/ServiceLog.swift
                 Service/StatusForwarder.swift Service/StaleState.swift Service/Session.swift Service/main.swift)
