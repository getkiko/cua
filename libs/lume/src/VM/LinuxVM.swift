import Foundation

/// Linux-specific virtual machine implementation
@MainActor
final class LinuxVM: VM {
    override init(
        vmDirContext: VMDirContext,
        virtualizationServiceFactory: @escaping (VMVirtualizationServiceContext) throws -> VMVirtualizationService = { try LinuxVirtualizationService(configuration: $0) },
        vncServiceFactory: @escaping (VMDirectory) -> VNCService = { DefaultVNCService(vmDirectory: $0) },
        displayPresenterFactory: @escaping @MainActor (DisplayMode, VNCService) -> VMDisplayPresenter = defaultDisplayPresenter
    ) {
        super.init(
            vmDirContext: vmDirContext,
            virtualizationServiceFactory: virtualizationServiceFactory,
            vncServiceFactory: vncServiceFactory,
            displayPresenterFactory: displayPresenterFactory
        )
    }

    override func getOSType() -> String {
        return "linux"
    }

    override func generateMachineIdentifier() -> Data {
        LinuxVirtualizationService.generateMachineIdentifier()
    }

    /// Linux VMs made by older versions have no identifier, or a macOS-format
    /// one from `clone`, so the framework gave them a random identity on each
    /// boot. Create one on the first boot and keep it from then on.
    override func ensurePersistentMachineIdentifier() throws {
        if let existing = vmDirContext.config.machineIdentifier,
            LinuxVirtualizationService.isValidMachineIdentifier(existing)
        {
            return
        }
        vmDirContext.config.setMachineIdentifier(generateMachineIdentifier())
        try vmDirContext.saveConfig()
        Logger.info(
            "Saved a new persistent Linux machine identifier",
            metadata: ["name": vmDirContext.name])
    }
    
    override func setup(
        ipswPath: String,
        cpuCount: Int,
        memorySize: UInt64,
        diskSize: UInt64,
        display: String
    ) async throws {

        try setDiskSize(diskSize)

        let service = try virtualizationServiceFactory(
            try createVMVirtualizationServiceContext(
                cpuCount: cpuCount,
                memorySize: memorySize,
                display: display
            )
        )
        guard let linuxService = service as? LinuxVirtualizationService else {
            throw VMError.internalError("Installation requires LinuxVirtualizationService")
        }

        try updateVMConfig(vmConfig: try VMConfig(
            os: getOSType(),
            cpuCount: cpuCount,
            memorySize: memorySize,
            diskSize: diskSize,
            macAddress: linuxService.generateMacAddress(),
            display: display,
            // Set by `ensurePersistentMachineIdentifier()` when the context above was made.
            machineIdentifier: vmDirContext.config.machineIdentifier ?? generateMachineIdentifier(),
            networkMode: vmDirContext.config.networkMode
        ))

        // Create NVRAM store for EFI
        try linuxService.createNVRAM(at: vmDirContext.nvramPath)
    }
} 
