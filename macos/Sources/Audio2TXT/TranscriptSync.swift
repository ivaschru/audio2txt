import Foundation

extension Item {
    // PUT can be retried after its response was lost, or after the link
    // was detached. Use the visible text for this account in both cases.
    // The old local recording can contain words the user has since removed.
    func firstUpload(_ owner: String) -> (text: Transcript?, edited: Bool) {
        if let draft = pendingEdits?[owner], let text = draft.document {
            return (text, draft.manual == true)
        }
        if let document = cabinetTexts[owner] {
            return (document, (detachedCabinetVersions?[owner] ?? 0) > 0)
        }
        return (localText, localEdited == true)
    }

    // Only compare the saved version of a human document. During typing a
    // temporarily empty field belongs on disk but is not a valid web edit.
    func sendableEdit(_ owner: String) -> LibraryEdit? {
        guard var edit = pendingEdits?[owner] else { return nil }
        if history(owner).conflict == true || edit.document?.emptyIndex != nil {
            edit.document = nil
        } else {
            edit.document = edit.document?.submitted
        }
        return edit.title == nil && edit.trash == nil && edit.document == nil ? nil : edit
    }

    mutating func clearTextEdit(_ owner: String) {
        guard var pending = pendingEdits?[owner] else { return }
        pending.document = nil
        pending.manual = nil
        pending.baseDocumentVersion = nil
        pendingEdits?[owner] = pending == LibraryEdit() ? nil : pending
    }

    mutating func reconcileTranscript(_ response: CloudDocument, owner: String, sent: Transcript?) {
        let entry = response.entry
        let revision = entry.documentVersion ?? entry.version
        let base = cachedDocument(owner)?.editable
        let isFirst = links[owner] == nil
        let device = deviceText?.editable
        var h = history(owner)
        if let legacy = legacyAlternative(owner) {
            h.previous = legacy
            h.reviewedLegacy = false
        }
        if isFirst, unconfirmedUploadOwner == owner || entry.localId == id || cloudJobs[owner] == entry.id {
            // Carry local recovery data over once, never across accounts.
            if h.original == nil { h.original = history("").original }
            if h.preview == nil { h.preview = history("").preview }
            if h.previous == nil { h.previous = history("").previous }
        }
        // An unchanged machine result is already the cached document. Save
        // the original only when the first edit would replace that result.
        if h.original == nil {
            h.original = response.original?.editable
            if revision > 0 && h.original == nil && links[owner]?.documentVersion == 0 {
                h.original = base
            }
        }
        if let preview = response.preview { h.preview = preview.editable }
        defer { putHistory(h, owner) }
        guard let remote = response.document?.withCabinetVersion(revision).editable else { return }
        let pending = pendingEdits?[owner]
        let draft = pending?.document?.withCabinetVersion(pending?.manual == true ? 1 : 0).editable
        // Interpret the sent snapshot using the server's revision. A new
        // manual edit may already be queued while a machine PUT returns.
        let acknowledged = sent?.withCabinetVersion(revision).editable
        let local = draft ?? (base == nil ? device : nil)
        guard let local else { return }

        if remote.matches(local.submitted) {
            clearTextEdit(owner)
            h.conflict = nil
            h.disputed = nil
            if h.reviewedLegacy != false { h.reviewedLegacy = true }
            return
        }

        // A legacy server can regroup a first manual split. Only retry as a
        // normal edit against that exact machine result, never over a web edit.
        let manual = pending?.manual == true || (draft == nil && localEdited == true)
        let firstRegrouped = revision == 0 && manual && base == nil &&
            remote.matches((sent ?? local.submitted).withCabinetVersion(0).editable)
        if firstRegrouped || remote.matches(acknowledged) {
            enqueue(owner) {
                $0.document = local.withCabinetVersion(0)
                $0.manual = true
                $0.baseDocumentVersion = revision
            }
            return
        }
        if draft == nil {
            // A cloud result may arrive while a local document still has no
            // link. Keep it available for comparison without replacing it.
            if manual || cloudJobs[owner] == entry.id || cloudJobs[owner] == entry.transcriptionJobId && cloudJobs[owner] != nil {
                h.reviewedLegacy = true
                enqueue(owner) {
                    $0.document = local.withCabinetVersion(0)
                    $0.manual = true
                    $0.baseDocumentVersion = revision
                }
                h.conflict = true
            } else if h.previous == nil && h.reviewedLegacy != true {
                h.previous = local
                h.reviewedLegacy = false
            }
            return
        }
        // A title-only response does not resolve a conflict. If the server
        // moved again, the previous list of disputed rows is no longer valid.
        if h.conflict == true {
            if !remote.matches(base) { h.disputed = nil }
            return
        }
        let merge = base.map { Transcript.merge(base: $0, local: local, remote: remote) }
        if let merge, merge.text.matches(remote) {
            clearTextEdit(owner)
            return
        }
        if merge?.conflicts != [] {
            h.conflict = true
            h.disputed = merge?.conflicts
        }
        enqueue(owner) {
            $0.document = (merge?.text ?? local).withCabinetVersion(0)
            $0.manual = true
            $0.baseDocumentVersion = revision
        }
    }
}

extension Item {
    // Older indexes kept the two results even after a successful upload.
    // Ignore the synthetic edit flag and grouping, but compare speaker names,
    // timestamps and actual manual line boundaries before hiding the old copy.
    func legacyAlternative(_ owner: String) -> Transcript? {
        if let h = histories?[owner] {
            return h.reviewedLegacy == false ? h.previous?.withCabinetVersion(1) : nil
        }
        guard pendingEdits?[owner]?.document == nil,
              let cached = cachedDocument(owner)?.editable, let device = deviceText?.editable,
              !cached.matches(device) else { return nil }
        return device
    }
}
