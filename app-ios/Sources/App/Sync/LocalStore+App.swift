import Foundation
import SwiftUI
import SyncEngine

extension LocalStore {
    convenience init() {
        let database: LocalDatabase
        let client: SyncClient
        do {
            database = try LocalDatabase()
            client = SyncClient(
                database: database.pool,
                schema: syncSchema,
                endpoint: AppEnvironment.apiURL.appending(path: "api"),
                token: { AppEnvironment.ownerToken }
            )
            try client.migrate()
            try Self.ensureLocalTablesAndIndexes(in: database.pool)
        } catch {
            fatalError("Could not open local database at \(LocalDatabase.url.path): \(error)")
        }
        self.init(database: database, client: client)
        client.start()
        watchSyncSpace()
        // Never seed default playlists before the first snapshot lands, or a fresh install would overwrite
        // the server's synced Queue with an empty `put`. Seed only after the first sync if still absent.
        Task { [weak self] in
            guard let self else { return }
            for await syncedAt in Observations({ [client = self.client] in client.lastSyncAt }) {
                if syncedAt != nil {
                    self.ensureDefaultPlaylists()
                    break
                }
            }
        }
    }
}
