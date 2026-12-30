"""Typed desktop model. Only explicit projections go to the WebView.
Changing a record requires running python3 desktop/protocol/generate.py.
The schema never describes UI widgets, callbacks, or executable commands.
"""

enums = {
    "UpdateStep": "check cancel openRelease skip later reveal download install apply useStable useBeta",
    "Effect": "mute curtain dim lock",
    "KeyPolicy": "inherit forward local",
    "DialKind": "address invitation deviceId",
    "LaunchMode": "desktop files mapping",
    "PathChoice": "direct automatic relay",
    "HandoffService": "rdp vnc ssh",
    "DiscoveryStep": "start stop refresh resolve",
    "BookEdit": "save remove merge overwrite discard",
    "DeviceTask": "connect files benchmark mapping forget wake clearWake probe",
    "MoveDirection": "up down",
    "CodeStep": "show hide copyId copyCode rotate",
    "RosterName": "blacklist whitelist",
    "RosterMode": "none blacklist whitelist",
    "ReportReason": "spam harassment fraud other",
    "PermissionAction": "screenRecording accessibility inputMonitoring recheck reveal",
    "AccessStep": "save revoke enableBoot disableBoot",
    "PromptChoice": "view control deny allowMicrophone stopMicrophone files mapping allowTarget",
    "PairStep": "copy generate restore showQr hideQr copyInvite",
    "ViewerStep": "tools grant withdraw disconnect note display",
    "ApplicationMode": "off openWindows registered",
    "ApplicationStep": "save register approve cancel remove",
    "HostGrant": "chat screenshot annotation speak listen files pen touch summary recording",
    "SessionStep": """
        back sendChat inviteReverse stopReverse acceptReverse chooseCamera stopCamera loadPorts startSerial
        stopSerial choosePdf startQueue sendJob stopPrint clearDrawing setPointer setCaption microphone
        allowNote matchDisplay restoreDisplay approveRecording denyRecording stopRecording
    """,
    "ReversePhase": "idle invited offered active",
    "ConsoleSection": "nodes lines plaza billing devices security checkin",
    "RelayMode": "private pending ready blocked paused offline",
    "RelayCatalog": "platform exchange",
    "InstallMethod": "docker systemd binary",
    "RelayStep": """
        copyId renewId save measure add edit toggle remove cancelEdit returnToAddress importCertificate
        fetchCertificate stopProbe discardCertificate acceptCertificate systemTrust probe
    """,
    "FileSide": "local remote",
    "FileItemType": "file directory volume",
    "FileNav": "up back refresh enter create location selectRoot",
    "FileProgress": "queued preparing transferring paused interrupted completed failed cancelled",
    "FileStep": """
        center reconnect cancelBrowse pickUpload map unmap goMapped chooseFolder clearFolder chooseScope
        pickSources startAll pauseAll cancelAll clearFinished
    """,
    "FileTargetStep": "browse scoped focus review resume remove approve deny pick revoke",
    "FileTaskStep": "start pause recover cancel remove",
    "FileList": "queue history",
    "ProxyScope": "account relay direct",
    "ProxyKind": "connect socks5",
    "MappingStep": "start stop remove edit",
    "MappingAccessStep": "enable disable review deny revoke forget",
    "DiagnosticStep": "preview list refresh details copy exportJson remove clear previous next clearIncident bootReports",
    "BenchmarkStep": """
        prepare duration reload selectAll direct relay select start skip stop connect filter previous next
        deleteRun clearRuns
    """,
    "BenchmarkPhase": "ready connecting measuring completed failed skipped",
    "BenchmarkKind": "session reachability",
    "AssistStep": "create claim reveal hide copy present stop",
    "AccountStep": """
        retry probe verify register forgot deviceCode cancelLogin logout web copyId
        createEnrollment copyEnrollment hideEnrollment syncBook dismissNotice
    """,
    "AccountDeviceStep": "rename remove",
    "AccountSharing": "incidents connections",
    "NoteStep": "list send open cancel delete",
    "NoteStatus": "allowed pending delivered",
    "WallStep": "add pause retry control remove",
}

records = {
    "Failure": "code:str field:str? message:str?",
    "SpendingPrompt": """
        id:str platform:bool available:str daily:str remaining:str threshold:str estimate:str? second:bool
    """,
    "SpendingChoice": "id:str accept:bool",
    "Document": "scope:str content:Content message:str? warning:str? spending:SpendingPrompt?",
    "OptionName": "id:str name:str",
    "Ref": "id:str",
    "Flag": "enabled:bool",
    "Chord": "key:u16 ctrl:bool alt:bool shift:bool meta:bool",
    "Binding": "id:str name:str chord:Chord? display:str?",
    "ShortcutChange": "id:str chord:Chord?",
    "MacPreferences": "scaling:str resize:bool cursor:bool audio:bool idle:bool strategy:str?",
    "PCPreferences": "quality:int controlAsCommand:bool commandAsControl:bool preferLan:bool curtain:bool",
    "RemoteEffect": "effect:Effect enabled:bool",
    "KeyboardOverride": "preference:KeyPolicy",
    "UnlockDraft": "credential:str password:str automatic:bool",
    "UnlockState": "credential:str saved:bool automatic:bool available:bool status:str account:bool",
    "PrivacyState": """
        id:str name:str ended:bool keyboardTitle:str keyboardDetail:str keyboardStatus:str
        overrideKeys:KeyPolicy? missingPermission:bool desktopStatus:str desktopActions:OptionName[] unavailable:bool
        status:str locked:bool muted:bool curtain:bool dim:bool lock:bool canDim:bool canLock:bool unlock:UnlockState?
    """,
    "SettingsState": """
        mac:MacPreferences? pc:PCPreferences? qualities:str[] language:str? bindings:Binding[]
        exceptions:Binding[] exceptionLimit:int canClear:bool sessions:OptionName[] privacy:PrivacyState?
    """,
    "AutoUpdate": "check:bool install:bool",
    "UpdateRequest": "target:str step:UpdateStep",
    "UpdateState": "target:str version:str? details:str connected:bool steps:UpdateStep[] primary:str? restarts:bool automatic:AutoUpdate channel:str?",
    "Nearby": "id:str name:str endpoint:str? saved:str?",
    "LanState": "items:Nearby[] adapters:OptionName[] selected:str? busy:bool status:str? resolved:str? version:str?",
    "Launcher": """
        requested:str? viewOnly:bool applications:bool appOnly:bool directTools:bool routes:OptionName[]
        handoff:HandoffService[] lan:LanState binding:str?
    """,
    "Dial": """
        kind:DialKind target:str port:u16 secret:str viewOnly:bool applicationOnly:bool remember:bool
        mode:LaunchMode path:PathChoice node:str? device:str? binding:str?
    """,
    "SystemTarget": "service:HandoffService host:str port:u16? user:str",
    "Scan": "step:DiscoveryStep adapter:str? device:str?",
    "WakePacket": "adapter:str mac:str",
    "BookValue": "name:str group:str tags:str[] pinned:bool",
    "BookRecord": """
        key:str title:str isGroup:bool draft:bool conflict:bool exists:bool busy:bool issue:str?
        value:BookValue groups:OptionName[]
    """,
    "BookChange": "key:str edit:BookEdit value:BookValue?",
    "OrderState": "version:str index:int count:int",
    "MoveItem": "version:str direction:MoveDirection",
    "WakeData": "mac:str broadcast:str port:u16 adapter:str?",
    "WakeState": "saved:WakeData? adapters:OptionName[] status:str?",
    "NodeOption": "id:str name:str latency:str?",
    "RecentConnection": "time:i64 detail:str",
    "DeviceCard": """
        name:str endpoint:str status:str? route:str? quality:str? thumbnail:str? lastSeen:i64?
        recent:RecentConnection[] saved:bool favorite:bool canConnect:bool files:bool mapping:bool
        benchmark:bool needsCode:bool viewOnly:bool applications:bool appOnly:bool order:OrderState?
        routes:NodeOption[] probing:bool wake:WakeState? book:BookRecord?
    """,
    "DeviceState": "card:DeviceCard?",
    "DeviceRequest": "task:DeviceTask viewOnly:bool? applicationOnly:bool? secret:str? node:str?",
    "RenameDevice": "name:str",
    "IdentityBadge": "key:str nid:str canReveal:bool code:str? reason:str lockedUntil:i64 busy:bool",
    "CodeChange": "key:str step:CodeStep",
    "IdentityRules": "permission:str verify:str codeStyle:str rotate:str lockAfterSession:bool?",
    "PolicyRestriction": "field:str value:str reason:str",
    "RosterEntry": "id:str list:RosterName name:str note:str addedAt:i64",
    "Visit": "id:str account:str device:str nid:str time:i64 result:str",
    "IdentityState": """
        badge:IdentityBadge? rules:IdentityRules? restrictions:PolicyRestriction[] passwordSet:bool
        canSet:bool minimum:int mode:RosterMode? entries:RosterEntry[] loaded:bool visits:Visit[]
        reports:bool status:str?
    """,
    "PolicyChange": "key:str rules:IdentityRules",
    "PasswordChange": "key:str password:str",
    "ModeChange": "key:str mode:RosterMode",
    "AddPrincipal": "key:str list:RosterName target:str note:str",
    "RemovePrincipal": "key:str list:RosterName id:str",
    "VisitAction": "key:str id:str reason:ReportReason?",
    "PermissionState": """
        capture:bool accessibility:bool monitoring:bool allowsControl:bool capsEnabled:bool capsRunning:bool
        active:bool location:str?
    """,
    "PermissionRequest": "action:PermissionAction",
    "BackgroundPrefs": "login:bool autoShare:bool preventSleep:bool minimize:bool? bonjour:bool? lock:bool?",
    "QualityPrefs": "preset:str edge:int? fps:int? bitrate:int?",
    "QualityState": """
        quality:QualityPrefs presets:OptionName[] edges:int[] frameRates:int[] bitrates:int[]
        nativeEdge:int? background:BackgroundPrefs editable:bool needsApproval:bool hint:str?
    """,
    "BootState": "enabled:bool canEnable:bool canDisable:bool note:str",
    "AccessState": """
        key:str? configured:bool expired:bool canExpire:bool expiresAt:i64? blocked:bool note:str
        warning:str? boot:BootState?
    """,
    "AccessChange": "key:str step:AccessStep pin:str? confirm:str? expiresAt:i64?",
    "VisitPrompt": "id:str peer:str microphone:bool allowInput:bool folder:str? mapping:bool? target:str?",
    "VisitAnswer": "id:str choice:PromptChoice",
    "DesktopShare": "code:str? microphone:str? micSession:str? wayland:bool",
    "HostOptions": "port:u16 display:str? control:bool lockNext:bool? bind:str? sessionMic:bool?",
    "DisplaySettings": "settings:HostOptions start:bool",
    "LiveVisitor": "id:str name:str status:str controls:bool canChange:bool tools:bool note:bool display:bool",
    "ViewerChange": "id:str step:ViewerStep expectedOwner:str?",
    "PairRequest": "step:PairStep address:str? secret:str? port:u16?",
    "ShareAddress": "address:str label:str",
    "SharingCode": "available:bool canRestore:bool endpoints:ShareAddress[] qrAddress:str? qr:str?",
    "TrustedViewer": "id:str name:str approvedAt:i64?",
    "DirectEndpoint": "ip:str port:u16? reverse:bool",
    "ApprovedApp": "id:str name:str detail:str",
    "HostApplications": """
        revision:str mode:ApplicationMode only:bool busy:bool canRegister:bool pending:ApprovedApp?
        apps:ApprovedApp[] notice:str?
    """,
    "ApplicationRequest": "revision:str step:ApplicationStep mode:ApplicationMode? only:bool? id:str?",
    "HostState": """
        status:str alert:str? settings:HostOptions displays:OptionName[] locked:bool changingDisplay:bool
        canStop:bool passwordNeeded:bool lockArmed:bool badge:IdentityBadge? pairing:SharingCode
        visitors:LiveVisitor[] trusted:TrustedViewer[] canPresent:bool presenting:bool audience:int
        maximum:int endpoint:DirectEndpoint? applications:HostApplications? tools:HostSession? desktopShare:DesktopShare?
    """,
    "GrantState": "grant:HostGrant enabled:bool",
    "ChatLine": "incoming:bool text:str",
    "ReverseState": "phase:ReversePhase notice:str?",
    "SharedCamera": "available:bool active:bool status:str?",
    "SerialState": "idle:bool ports:OptionName[] status:str",
    "PrintState": "available:bool queueAvailable:bool active:bool queued:bool job:str? thumbnail:str? status:str",
    "TalkState": "active:bool devices:OptionName[] selected:str? status:str?",
    "DrawingPoint": "x:u16 y:u16",
    "DrawingPointer": "x:u16 y:u16 label:str",
    "DrawingState": """
        token:str? width:int height:int pointing:bool pointersAvailable:bool label:str local:DrawingPoint[][]
        remote:DrawingPoint[][] pointers:DrawingPointer[] thumbnail:str?
    """,
    "HostSession": """
        key:str name:str ended:bool status:str? grants:GrantState[] messages:ChatLine[] chatReady:bool
        canMatch:bool canRestore:bool canNote:bool reverse:ReverseState? camera:SharedCamera?
        serial:SerialState? print:PrintState? drawing:DrawingState? talk:TalkState? recordingRequested:bool
        recordingActive:bool recordingAudio:bool?
    """,
    "HostGrantRequest": "key:str grant:HostGrant enabled:bool",
    "HostSessionRequest": "key:str step:SessionStep id:str? text:str? enabled:bool?",
    "CheckInBonus": "exchangeBytes:str platformDailyBytes:str boostGroup:str boostHours:int",
    "CheckInMilestone": "day:int exchangeBytes:str platformDailyBytes:str boostGroup:str boostHours:int",
    "CheckInReceipt": """
        date:str at:i64 timezoneOffsetMinutes:i64 version:i64 source:str streak:int cycleDay:int monthCount:int
        group:str groupBps:int linearBps:int drawBytes:str baseExchange:str basePlatform:str
        streakBonus:CheckInBonus? monthlyBonus:CheckInBonus? exchangeBytes:str platformBytes:str
        platformUnlimited:bool boostGroup:str boostUntil:i64 boostOutcome:str transferID:str limits:str[]?
    """,
    "CheckInSummary": """
        enabled:bool date:str timezoneOffsetMinutes:i64 nextAt:i64 signed:bool reasonCode:str
        streak:int longestStreak:int totalDays:int monthCount:int cycleDay:int cycleLength:int
        milestones:CheckInMilestone[]? nextMonthly:CheckInMilestone? minBytes:str maxBytes:str
        platformBytes:str platformUnlimited:bool group:str groupBps:int limits:str[]? webPOWBits:int
        receipt:CheckInReceipt?
    """,
    "RelayHub": """
        updated:i64 available:str held:str earned:str spent:str platformDaily:str platformRemaining:str
        platformReported:bool enabled:bool consume:bool canConsume:bool canRegister:bool canShare:bool
        consumptionRevision:i64 qualityFirst:bool? priorityRevision:i64? preferences:RelayPreferences mine:OwnRelay[] plaza:PlazaEntry[]
        leaders:Contributor[] checkIn:CheckInSummary?
    """,
    "OwnRelay": """
        id:str name:str region:str carrier:str registered:bool canProbe:bool checking:bool checked:i64
        udp:bool rttUs:i64? load:int? kbps:str monthly:str committed:str concurrent:i64 startMinute:int
        endMinute:int shared:bool verified:bool state:RelayMode revision:i64
    """,
    "RelayPreferences": "revision:i64 region:str ownOnly:bool threshold:str",
    "PlazaEntry": """
        id:str nickname:str region:str carrier:str favorite:bool udp:bool rttUs:i64? load:int? uptime7:int?
        uptime30:int?
    """,
    "Contributor": "alias:str bytes:str",
    "AvailableRelay": """
        id:str name:str catalog:RelayCatalog platform:bool enabled:bool region:str? state:str?
        registered:bool? peers:str[]
    """,
    "TrafficState": """
        connected:bool loading:bool proxy:bool group:str? cached:QuotaSummary? hub:RelayHub? options:AvailableRelay[]
        deploying:bool deployment:Deployment? caution:str?
    """,
    "Deployment": "id:str expires:i64 docker:str systemd:str binary:str",
    "RelayInstall": "name:str address:str region:str carrier:str",
    "CopyInstall": "id:str method:InstallMethod",
    "PriorityChange": "enabled:bool revision:i64",
    "ConsumeChange": "enabled:bool revision:i64 consent:bool",
    "GuardChange": "ownOnly:bool revision:i64 threshold:str",
    "RegionChange": "region:str revision:i64",
    "RelayToggle": "id:str enabled:bool revision:i64",
    "ShareNode": "id:str enabled:bool revision:i64 consent:bool",
    "ProbeNode": "id:str revision:i64",
    "LocalRelayChange": "id:str enabled:bool catalog:RelayCatalog",
    "WebTarget": "section:ConsoleSection",
    "QuotaSummary": "updated:i64 qualityFirst:bool consume:bool available:str held:str",
    "RelaySettings": """
        localId:str? enabled:bool canToggle:bool editable:bool locked:bool changed:bool canMeasure:bool
        measuring:bool viewOnly:bool nodes:ConfiguredNode[] editor:RelayEditor? manualDial:bool
        syncedEnabled:bool? syncedId:str? canToggleSynced:bool?
    """,
    "ConfiguredNode": """
        id:str name:str address:str synced:bool disabled:bool? issue:str? registered:bool? connect:bool version:str?
        versionStatus:str? capabilities:str[] latency:float? attempts:int failures:int
    """,
    "RelayEditor": "adding:bool name:str address:str endpoint:str? trust:str? candidate:str? expires:i64? fetching:bool manualPin:bool?",
    "RelayChange": "action:RelayStep id:str?",
    "RelayAddress": "name:str address:str",
    "RelaySecret": "access:str fingerprint:str?",
    "RelayRegistration": "enabled:bool synced:bool?",
    "RelayConnect": "id:str? address:str? access:str? fingerprint:str? device:str code:str viewOnly:bool",
    "FileRead": "side:FileSide directory:str offset:int",
    "FileBlock": "directory:str offset:int rows:FileRow[]",
    "FileRow": "name:str type:FileItemType label:str size:str modified:float? transferable:bool",
    "FilePane": """
        id:str path:str count:int busy:bool warning:str? truncated:bool up:bool back:bool refresh:bool
        create:bool pick:bool receive:bool locations:OptionName[]
    """,
    "FileMove": "side:FileSide directory:str action:FileNav index:int? location:str? name:str?",
    "FileSelection": "side:FileSide directory:str destination:str selection:str",
    "FileFocus": "id:str step:FileTargetStep",
    "FileControl": "step:FileStep local:str? remote:str?",
    "FileRecord": "id:str name:str detail:str steps:FileTargetStep[]",
    "FileTask": """
        id:str name:str upload:bool? progress:FileProgress transferred:str? total:str? speed:float?
        problem:str? source:str? destination:str? steps:FileTaskStep[]
    """,
    "FileTaskCommand": "id:str step:FileTaskStep",
    "FilePageChange": "list:FileList offset:int",
    "FileQueue": "count:int offset:int tasks:FileTask[]",
    "FileService": "enabled:bool accepting:bool limited:bool folder:str? status:str",
    "SetFileService": "enabled:bool accepting:bool limited:bool",
    "FileDistribution": "folder:str? names:str[] devices:OptionName[] staged:bool",
    "SendDistribution": "devices:str[]",
    "ExternalDrop": "id:str names:str[] local:bool remote:bool",
    "ConfirmDrop": "id:str side:FileSide? directory:str?",
    "TransferPrice": "platform:bool available:str? remaining:str? threshold:str?",
    "FileSession": """
        id:str title:str status:str ready:bool distribution:bool local:FilePane? remote:FilePane?
        drop:ExternalDrop? folder:str? mapped:str? price:TransferPrice? allowBatch:bool
    """,
    "FileCenter": """
        session:FileSession? targets:FileRecord[] sessions:FileRecord[] approvals:FileRecord[]
        history:FileRecord[] historyCount:int historyOffset:int queue:FileQueue actions:FileStep[]
        service:FileService? distribution:FileDistribution? busy:bool status:str? warning:str?
    """,
    "ProxyProfile": "scope:ProxyScope enabled:bool kind:ProxyKind host:str port:str authentication:bool",
    "ProxyStatus": "profile:ProxyProfile unreadable:bool",
    "ProxyState": "profiles:ProxyStatus[]",
    "ProxyWrite": "profile:ProxyProfile username:str password:str",
    "MappingDevice": "id:str name:str routes:OptionName[] connected:bool",
    "MappingForm": "device:str route:str? name:str local:str host:str port:str session:bool editing:bool",
    "MappingWrite": "form:MappingForm start:bool",
    "MappingRule": "id:str name:str detail:str? status:str enabled:bool device:str? route:str? session:bool",
    "MappingAccess": "enabled:bool status:str pending:OptionName[] allowed:OptionName[] trusted:OptionName[]",
    "MappingState": """
        persistent:bool devices:MappingDevice[] rules:MappingRule[] editor:MappingForm?
        access:MappingAccess? error:str?
    """,
    "MappingChange": "id:str step:MappingStep",
    "MappingSwitch": "id:str? device:str route:str?",
    "MappingPermission": "step:MappingAccessStep id:str?",
    "TimelineSample": """
        start:float end:float path:str fps:float? low:float? high:float? rtt:float? udp:float? loss:float?
        throughput:float?
    """,
    "QualityMetrics": "duration:float bytes:str frames:int fps:float? rtt:float? udp:float? loss:float? throughput:float?",
    "QualitySegment": "name:str detail:str metrics:QualityMetrics",
    "Volume": "name:str sent:str received:str",
    "DiagnosticDetail": """
        id:str name:str context:str timeline:TimelineSample[] overview:QualityMetrics variation:float?
        low:float? drops:int idle:float relayed:float? saved:float? paths:Volume[] channels:Volume[]
        segments:QualitySegment[]
    """,
    "ReportItem": "id:str name:str detail:str",
    "AddressUsage": "total:int offset:int rows:Volume[]",
    "DiagnosticState": """
        reports:ReportItem[] addresses:AddressUsage? preview:str? detail:DiagnosticDetail? saving:bool
        incident:str? clearable:bool bootReports:bool error:str?
    """,
    "DiagnosticRequest": "step:DiagnosticStep id:str?",
    "BenchmarkRequest": "step:BenchmarkStep id:str? value:int? selected:bool? revision:str?",
    "BenchmarkRoute": """
        id:str name:str relay:bool selected:bool phase:BenchmarkPhase elapsed:float? duration:float?
        note:str? rtt:float? fps:float? mbps:float? jitter:float? attempts:int? replies:int?
        connectable:bool
    """,
    "BenchmarkRun": "id:str name:str date:str entries:str[] recommendation:str?",
    "BenchmarkArchive": """
        scopes:OptionName[] filter:str everything:bool revision:str total:int offset:int assessment:str[]
        results:BenchmarkRun[]
    """,
    "BenchmarkState": """
        kind:BenchmarkKind target:str? title:str targets:OptionName[] running:bool durations:int[]
        duration:int finished:int routes:BenchmarkRoute[] notes:str[] telemetry:str? recommendation:str?
        error:str? archive:BenchmarkArchive?
    """,
    "AssistState": "available:bool status:str current:str? invitation:bool qr:str? viewing:bool control:bool camera:bool",
    "AssistRequest": "step:AssistStep current:str? code:str?",
    "AccountLogin": """
        url:str configured:bool register:bool forgot:bool verify:bool pending:bool
        message:str? expires:i64? code:str? hint:str?
    """,
    "AccountDevice": "id:str name:str nid:str platform:str local:bool inspect:str?",
    "EnrollmentQR": "key:str qr:str? expires:i64",
    "AccountDirect": "enabled:bool confirm:bool",
    "TelemetrySetting": "kind:AccountSharing enabled:bool canEnable:bool",
    "AccountGroup": "id:str entry:BookRecord",
    "AccountBook": "entries:AccountGroup[] busy:bool issue:str?",
    "SessionNote": "id:str device:str incoming:bool status:NoteStatus message:str?",
    "AccountProfile": """
        name:str server:str device:str nid:str? suspended:bool online:bool direct:AccountDirect?
        devices:AccountDevice[] telemetry:TelemetrySetting[] enrollment:EnrollmentQR? approval:OptionName?
        book:AccountBook? notes:SessionNote[]?
    """,
    "AccountState": """
        busy:bool unavailable:bool login:AccountLogin? profile:AccountProfile? error:str? status:str?
        notices:OptionName[]
    """,
    "AccountRequest": "step:AccountStep id:str?",
    "SignIn": "username:str password:str totp:str",
    "AccountLink": "link:str",
    "AccountDeviceChange": "id:str step:AccountDeviceStep name:str?",
    "AccountCode": "code:str",
    "AccountApproval": "id:str approve:bool",
    "SetTelemetry": "kind:AccountSharing enabled:bool",
    "NoteChange": "step:NoteStep id:str? body:str?",
    "WallDevice": "id:str name:str nid:str platform:str enabled:bool watching:bool",
    "WallTile": "id:str name:str status:str lastFrame:str? image:str? retry:bool control:bool active:bool",
    "WallState": "limit:int edge:int fps:int focused:bool devices:WallDevice[] tiles:WallTile[] error:str?",
    "WallRequest": "step:WallStep id:str?",
}

# One discriminated payload per destination. A Scope belongs to a single
# live destination, and the controller rechecks every referenced model.
views = {
    "settings": "SettingsState",
    "updates": "UpdateState",
    "launcher": "Launcher",
    "devices": "DeviceState",
    "identity": "IdentityState",
    "permissions": "PermissionState",
    "quality": "QualityState",
    "access": "AccessState",
    "sharing": "HostState",
    "lines": "TrafficState",
    "relay": "RelaySettings",
    "files": "FileCenter",
    "proxy": "ProxyState",
    "mappings": "MappingState",
    "history": "DiagnosticState",
    "benchmark": "BenchmarkState",
    "assistance": "AssistState",
    "account": "AccountState",
    "wall": "WallState",
}

commands = {
    "settings": {
        "assignShortcut": "ShortcutChange", "resetShortcuts": None,
        "addException": "Chord", "removeException": "Chord",
        "saveMacPreferences": "MacPreferences", "savePcPreferences": "PCPreferences",
        "setLanguage": "Ref", "openReceivedFiles": None,
        "inspectPrivacy": "Ref", "leavePrivacy": None, "setKeyboard": "KeyboardOverride",
        "showKeyboardPermissions": None, "desktopAction": "Ref", "setEffect": "RemoteEffect",
        "saveUnlock": "UnlockDraft", "removeUnlock": "Ref", "unlockNow": "Ref",
    },
    "updates": {"updateApp": "UpdateRequest", "setAutoUpdate": "AutoUpdate"},
    "launcher": {
        "dial": "Dial",
        "testPairing": "Dial",
        "discover": "Scan",
        "wakeNearby": "WakePacket",
        "openSystemClient": "SystemTarget",
    },
    "devices": {
        "deviceAction": "DeviceRequest",
        "setFavorite": "Flag",
        "renameDevice": "RenameDevice",
        "reorderDevice": "MoveItem",
        "saveWake": "WakeData",
        "editBook": "BookChange",
    },
    "identity": {
        "identityCode": "CodeChange",
        "updatePolicy": "PolicyChange",
        "setIdentityPassword": "PasswordChange",
        "clearIdentityPassword": "Ref",
        "loadRoster": "Ref",
        "setRosterMode": "ModeChange",
        "addPrincipal": "AddPrincipal",
        "removePrincipal": "RemovePrincipal",
        "blockVisitor": "VisitAction",
        "reportVisitor": "VisitAction",
    },
    "permissions": {
        "checkPermission": "PermissionRequest",
    },
    "quality": {
        "setQuality": "QualityPrefs",
        "setBackground": "BackgroundPrefs",
        "manageLoginItems": None,
    },
    "access": {
        "changeAccess": "AccessChange",
    },
    "sharing": {
        "answerVisitor": "VisitAnswer",
        "revealPairing": "Flag",
        "configureHost": "DisplaySettings",
        "endHost": None,
        "clearLock": None,
        "setPairing": "PairRequest",
        "trustRefresh": None,
        "trustRevoke": "Ref",
        "presentScreen": "Ref",
        "setEndpoint": "DirectEndpoint",
        "clearEndpoint": None,
        "changeViewer": "ViewerChange",
        "changeApplications": "ApplicationRequest",
        "changeGrant": "HostGrantRequest",
        "hostSession": "HostSessionRequest",
    },
    "lines": {
        "readHub": None,
        "checkIn": None,
        "startDeployment": None,
        "deployRelay": "RelayInstall",
        "copyDeployment": "CopyInstall",
        "hideDeployment": None,
        "changePriority": "PriorityChange",
        "changeConsume": "ConsumeChange",
        "changeGuard": "GuardChange",
        "preferRegion": "RegionChange",
        "favoriteRelay": "RelayToggle",
        "publishRelay": "ShareNode",
        "probeRelay": "ProbeNode",
        "localRelay": "LocalRelayChange",
        "webTarget": "WebTarget",
    },
    "relay": {
        "changeRelay": "RelayChange",
        "relayRegistration": "RelayRegistration",
        "setRelayAddress": "RelayAddress",
        "storeRelay": "RelaySecret",
        "dialRelay": "RelayConnect",
    },
    "files": {
        "answerSpending": "SpendingChoice",
        "readDirectory": "FileRead",
        "browseFiles": "FileMove",
        "transferItems": "FileSelection",
        "fileAction": "FileControl",
        "fileTarget": "FileFocus",
        "fileTask": "FileTaskCommand",
        "filePage": "FilePageChange",
        "fileService": "SetFileService",
        "distributeFiles": "SendDistribution",
        "dropFiles": "ConfirmDrop",
    },
    "proxy": {
        "saveProxy": "ProxyWrite",
    },
    "mappings": {
        "addMapping": None,
        "leaveMapping": None,
        "saveMapping": "MappingWrite",
        "changeMapping": "MappingChange",
        "switchMapping": "MappingSwitch",
        "mappingPermission": "MappingPermission",
    },
    "history": {
        "diagnostic": "DiagnosticRequest",
    },
    "benchmark": {
        "benchmarkAction": "BenchmarkRequest",
    },
    "assistance": {
        "assistAction": "AssistRequest",
    },
    "account": {
        "accountAction": "AccountRequest",
        "signIn": "SignIn",
        "signInLink": "AccountLink",
        "setAccountDirect": "AccountDirect",
        "accountDevice": "AccountDeviceChange",
        "lookupEnrollment": "AccountCode",
        "authorizeEnrollment": "AccountApproval",
        "setTelemetry": "SetTelemetry",
        "sessionNote": "NoteChange",
    },
    "wall": {
        "wallAction": "WallRequest",
    },
}
