import Foundation

nonisolated enum VideoMiningHistoryMedia: Equatable, Sendable {
    case localFile(URL)
    case remote(RemoteVideoIdentity)
}

struct VideoMiningHistoryDestination: Equatable {
    let media: VideoMiningHistoryMedia
    let subtitleURL: URL?
    let embeddedSubtitleTrackID: Int?
    let seekTime: TimeInterval
    let subtitleRange: ClosedRange<TimeInterval>?
}

enum VideoMiningHistoryNavigationResolution: Equatable {
    case ready(VideoMiningHistoryDestination)
    case missingVideo
    case missingSubtitle
    case legacySourceUnavailable
}

enum VideoMiningHistoryNavigationResolver {
    static func resolve(
        item: VideoMiningHistoryItem,
        currentVideoURL: URL?,
        subtitleDelay: TimeInterval,
        fileManager: FileManager = .default
    ) -> VideoMiningHistoryNavigationResolution {
        let media: VideoMiningHistoryMedia
        if let remoteIdentity = item.remoteVideoIdentity {
            media = .remote(remoteIdentity)
        } else if let videoPath = item.videoPath {
            guard fileManager.fileExists(atPath: videoPath) else {
                return .missingVideo
            }
            media = .localFile(URL(fileURLWithPath: videoPath).standardizedFileURL)
        } else {
            guard let currentVideoURL,
                  currentVideoURL.lastPathComponent == item.videoFileName else {
                return .legacySourceUnavailable
            }
            media = .localFile(currentVideoURL.standardizedFileURL)
        }

        let subtitleURL: URL?
        if item.remoteVideoIdentity != nil || item.subtitleFormat == .embedded {
            subtitleURL = nil
        } else if let subtitlePath = item.subtitleSourcePath {
            guard fileManager.fileExists(atPath: subtitlePath) else {
                return .missingSubtitle
            }
            subtitleURL = URL(fileURLWithPath: subtitlePath).standardizedFileURL
        } else if item.subtitleFormat != nil {
            return .missingSubtitle
        } else {
            subtitleURL = nil
        }

        let subtitleStart = max(0, item.cueStart + subtitleDelay)
        let subtitleRange = VideoMiningHistoryFocusResolver.playbackRange(
            for: item,
            subtitleDelay: subtitleDelay
        )
        return .ready(
            VideoMiningHistoryDestination(
                media: media,
                subtitleURL: subtitleURL,
                embeddedSubtitleTrackID: item.embeddedSubtitleTrackID,
                seekTime: subtitleStart,
                subtitleRange: subtitleRange
            )
        )
    }

    static func clampedPlaybackRange(
        _ range: ClosedRange<TimeInterval>,
        duration: TimeInterval
    ) -> ClosedRange<TimeInterval>? {
        let upperLimit = duration > 0 ? duration : .greatestFiniteMagnitude
        let start = min(max(range.lowerBound, 0), upperLimit)
        let end = min(max(range.upperBound, 0), upperLimit)
        return end > start ? start...end : nil
    }
}

enum VideoMiningHistoryFocusResolver {
    static func playbackRange(
        for item: VideoMiningHistoryItem,
        subtitleDelay: TimeInterval
    ) -> ClosedRange<TimeInterval>? {
        let start = max(0, item.cueStart + subtitleDelay)
        let end = max(0, item.cueEnd + subtitleDelay)
        return end > start ? start...end : nil
    }

    static func currentItem(
        in items: [VideoMiningHistoryItem],
        currentMediaIdentity: VideoMediaIdentity?,
        currentVideoURL: URL?,
        playbackTime: TimeInterval,
        subtitleDelay: TimeInterval
    ) -> VideoMiningHistoryItem? {
        items.last { item in
            matchesCurrentMedia(
                item,
                currentMediaIdentity: currentMediaIdentity,
                currentVideoURL: currentVideoURL
            )
                && playbackRange(for: item, subtitleDelay: subtitleDelay)?
                    .contains(playbackTime) == true
        }
    }

    static func relativeItem(
        in items: [VideoMiningHistoryItem],
        currentMediaIdentity: VideoMediaIdentity?,
        currentVideoURL: URL?,
        playbackTime: TimeInterval,
        subtitleDelay: TimeInterval,
        offset: Int
    ) -> VideoMiningHistoryItem? {
        let currentItemID = currentItem(
            in: items,
            currentMediaIdentity: currentMediaIdentity,
            currentVideoURL: currentVideoURL,
            playbackTime: playbackTime,
            subtitleDelay: subtitleDelay
        )?.id
        let candidates = orderedItems(
            in: items,
            currentMediaIdentity: currentMediaIdentity,
            currentVideoURL: currentVideoURL,
            subtitleDelay: subtitleDelay
        )
        guard !candidates.isEmpty else { return nil }

        if let currentItemID,
           let index = candidates.firstIndex(where: { $0.id == currentItemID }) {
            guard candidates.count > 1 else { return nil }
            return candidates[(index + offset + candidates.count) % candidates.count]
        }

        if offset > 0 {
            return candidates.first {
                max(0, $0.cueStart + subtitleDelay) > playbackTime
            } ?? candidates[0]
        }
        return candidates.last {
            max(0, $0.cueStart + subtitleDelay) < playbackTime
        } ?? candidates[candidates.count - 1]
    }

    private static func orderedItems(
        in items: [VideoMiningHistoryItem],
        currentMediaIdentity: VideoMediaIdentity?,
        currentVideoURL: URL?,
        subtitleDelay: TimeInterval
    ) -> [VideoMiningHistoryItem] {
        items
            .filter { item in
                matchesCurrentMedia(
                    item,
                    currentMediaIdentity: currentMediaIdentity,
                    currentVideoURL: currentVideoURL
                ) && playbackRange(for: item, subtitleDelay: subtitleDelay) != nil
            }
            .sorted { first, second in
                let firstStart = max(0, first.cueStart + subtitleDelay)
                let secondStart = max(0, second.cueStart + subtitleDelay)
                if firstStart != secondStart {
                    return firstStart < secondStart
                }
                if first.createdAt != second.createdAt {
                    return first.createdAt < second.createdAt
                }
                return first.id < second.id
            }
    }

    static func matchesCurrentMedia(
        _ item: VideoMiningHistoryItem,
        currentMediaIdentity: VideoMediaIdentity?,
        currentVideoURL: URL?
    ) -> Bool {
        if let remoteIdentity = item.remoteVideoIdentity {
            return currentMediaIdentity == remoteIdentity.mediaIdentity
        }

        let currentLocalURL = currentMediaIdentity?.localURL
            ?? (currentVideoURL?.isFileURL == true ? currentVideoURL : nil)
        guard let currentLocalURL else { return false }

        if let videoPath = item.videoPath {
            return URL(fileURLWithPath: videoPath).standardizedFileURL.path
                == currentLocalURL.standardizedFileURL.path
        }
        return currentLocalURL.lastPathComponent == item.videoFileName
    }
}
