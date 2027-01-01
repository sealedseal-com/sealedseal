import SealedSealCore

extension VaultBrowser {
    /// `nil` when it is not known, for example because the item has just been removed.
    public func status(of id: FileID) async -> ItemStatus? {
        do { return try await service.status(of: id) } catch {
            if error as? VaultError == .locked { report(error) }
            return nil
        }
    }

    /// Puts the status into `statuses`. An answer from before a newer load is dropped; that load asks again.
    func loadStatus(of id: FileID) async {
        let number = revision
        let status = await status(of: id)
        guard !isLocked, !Task.isCancelled, number == revision else { return }
        statuses[id] = status
        currentStatuses.insert(id)
    }

    func rowAppeared(_ id: FileID) { shownRows[id, default: 0] += 1 }

    func rowDisappeared(_ id: FileID) { shownRows[id] = shownRows[id].flatMap { $0 > 1 ? $0 - 1 : nil } }

    /// Tells the vault which rows are on the screen. Scrolling changes them many times a second, so only what is left after
    /// a while, and always one report after the other.
    func reportShownItems() {
        guard shownItemsReport == nil else { return }
        shownItemsReport = Task {
            await pauseUsageUpdates(.milliseconds(300))
            // From here on a change starts another report.
            shownItemsReport = nil
            guard !isLocked else { return }
            await service.setShownItems(isCovered ? [] : Set(shownRows.keys))
        }
    }

    /// After a change of the content that is not a change of the catalog, such as a finished download.
    func refreshShownStatuses() async {
        guard isSynchronized else { return }
        // The others are asked for again when somebody needs them.
        currentStatuses.formIntersection(shownRows.keys)
        for id in shownRows.keys { await loadStatus(of: id) }
    }

    /// Content came to this device or left it, but nothing else has changed. `usage` follows at most about once a second,
    /// always also after the last change.
    func contentDidMove() {
        guard !isLocked else { return }
        isUsageStale = true
        guard usageUpdates == nil else { return }
        usageUpdates = Task {
            while isUsageStale, !isLocked {
                let start = now()
                // After another error the next change asks again.
                do { try await loadUsage() } catch { if error as? VaultError == .locked { report(error) } }
                // A large vault takes longer and must have time for other work. But the app may also have been suspended.
                await pauseUsageUpdates(min(max(.seconds(1), start.duration(to: now()) * 20), .seconds(30)))
            }
            usageUpdates = nil
        }
    }

    static func sleep(_ duration: Duration) async { try? await Task.sleep(for: duration) }

    /// Waits for a question that already runs, which may not know about the last change. So the answers come in order.
    func loadUsage() async throws {
        while let running = usageQuery { _ = await running.result }
        let query = Task {
            defer { usageQuery = nil }
            isUsageStale = false
            let answer = try await service.usage()
            if !isLocked { usage = answer }
        }
        usageQuery = query
        try await query.value
    }

    /// Only for the modes in the menu of the item, so not when it is known already or when there are no modes.
    func loadStatusForMenu(of id: FileID) async {
        guard isSynchronized, !currentStatuses.contains(id), !Task.isCancelled else { return }
        await loadStatus(of: id)
    }

    /// The menu needs the status of every selected item, but only the rows on the screen ask for theirs.
    func loadSelectedStatuses() async {
        for entry in selectedItems { await loadStatusForMenu(of: entry.id) }
    }

    /// `nil` when the vault does not synchronize, because then nothing could be removed or downloaded, and until the
    /// status of all the items is known.
    func modeChoice(for entries: [CatalogEntry]) -> ModeChoice? {
        guard isSynchronized else { return nil }
        let items = entries.compactMap { entry in statuses[entry.id].map { (kind: entry.kind, status: $0) } }
        guard items.count == entries.count else { return nil }
        return ModeChoice(items) { folder($0)?.entry.name }
    }

    /// Those of the files that wait for Wi-Fi, as far as their status is known.
    func waitingForWiFi(_ entries: [CatalogEntry]) -> [FileID] {
        entries.filter { $0.kind != .folder && statuses[$0.id]?.state == .waitingForWiFi }.map(\.id)
    }

    func uploadOverCellular(_ ids: [FileID]) async {
        await change { try await service.uploadOverCellular(ids) }
    }

    func setMode(_ mode: StorageMode, of ids: [FileID]) async {
        await changeEach(ids) { id in try await service.setMode(mode, of: id) }
    }

    /// Only this once; the modes of the items stay.
    func removeFromDevice(_ ids: [FileID]) async {
        var (staying, refused) = (0, 0)
        await changeEach(ids) { id in
            do { staying += try await service.removeFromDevice(id) } catch VaultError.notInCloudYet(let files) {
                refused += files
            }
        }
        // Another error is more important.
        guard !isLocked, problem == nil, staying + refused > 0 else { return }
        problem =
            staying == 0 && refused == 1
            ? .vault(.notInCloudYet(files: 1)) : .filesStay(count: staying + refused)
    }
}
