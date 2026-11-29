import Foundation

/// Runs one authentication refresh for any number of concurrent requests that fail with `401 Unauthorized`.
///
/// Create one coordinator and pass it to every ``NetworkingController`` that uses the same credentials.
public actor AuthenticationCoordinator {
    private(set) var refreshCount = 0
    private var inFlightRefresh: (id: UUID, task: Task<Bool, Never>)?
    
    @TaskLocal private static var refreshID: UUID?
    
    /// Creates a coordinator to share between the controllers that use the same credentials.
    public init() {}
    
    func refresh(sentAt requestRefreshCount: Int, _ renew: @escaping @Sendable () async -> Bool) async -> Bool {
        if requestRefreshCount < refreshCount {
            return true
        }
        
        if let inFlightRefresh {
            let isRequestMadeByThisRefresh = inFlightRefresh.id == Self.refreshID
            return isRequestMadeByThisRefresh ? false : await inFlightRefresh.task.value
        }
        
        let id = UUID()
        let task = Task { await Self.$refreshID.withValue(id) { await renew() } }
        inFlightRefresh = (id, task)
        
        let isRefreshed = await task.value
        if isRefreshed {
            refreshCount += 1
        }
        inFlightRefresh = nil
        
        return isRefreshed
    }
}
