import Foundation

/// Pure validation helpers ensuring cached composer and stop_button handles belong to the
/// active content subtree instead of detached ("ghost") SwiftUI nodes that still have a visible frame.
enum CachedAXValidation {
    static func resolveComposer<Element>(
        cached: Element?,
        contentIsWindow: Bool,
        isLive: (Element) -> Bool,
        belongsToContent: (Element) -> Bool,
        belongsToWindow: (Element) -> Bool,
        findInContent: () -> Element?,
        findInWindow: () -> Element?,
        isSame: (Element, Element) -> Bool,
        clearCache: () -> Void,
        storeCache: (Element) -> Void
    ) -> Element? {
        if let existing = cached, isLive(existing) {
            if let currentInContent = findInContent() {
                if belongsToContent(existing) && isSame(currentInContent, existing) {
                    return existing
                }
                clearCache()
                storeCache(currentInContent)
                return currentInContent
            }
            if !contentIsWindow, let currentInWindow = findInWindow() {
                if belongsToWindow(existing) && isSame(currentInWindow, existing) {
                    return existing
                }
                clearCache()
                storeCache(currentInWindow)
                return currentInWindow
            }
            clearCache()
            return nil
        }

        clearCache()
        var found = findInContent()
        if found == nil && !contentIsWindow {
            found = findInWindow()
        }
        guard let found else { return nil }
        storeCache(found)
        return found
    }

    static func resolveStopButton<Element>(
        cached: Element?,
        isCachedValidStopInContent: (Element) -> Bool,
        clearCachedStop: () -> Void,
        composerContainer: Element?,
        isContainerValidInContent: (Element) -> Bool,
        clearComposerContainer: () -> Void,
        findInContainer: (Element) -> Element?,
        findInContent: () -> Element?,
        storeStop: (Element) -> Void,
        storeContainerIfNil: (Element) -> Void
    ) -> Element? {
        if let cached {
            if isCachedValidStopInContent(cached) {
                return cached
            }
            clearCachedStop()
        }
        if let container = composerContainer {
            if isContainerValidInContent(container) {
                if let local = findInContainer(container) {
                    storeStop(local)
                    return local
                }
            } else {
                clearComposerContainer()
            }
        }
        if let found = findInContent() {
            storeStop(found)
            storeContainerIfNil(found)
            return found
        }
        return nil
    }

    static func resolveComposerContainerRoot<Element>(
        cachedContainer: Element?,
        content: Element,
        isValidInContent: (Element) -> Bool,
        clearContainer: () -> Void
    ) -> Element {
        if let container = cachedContainer {
            if isValidInContent(container) {
                return container
            }
            clearContainer()
        }
        return content
    }

    static func resolveSendButton<Element>(
        cached: Element?,
        isCachedValidInContent: (Element) -> Bool,
        clearCached: () -> Void,
        composerContainer: Element?,
        isContainerValidInContent: (Element) -> Bool,
        clearComposerContainer: () -> Void,
        findInContainer: (Element) -> Element?,
        findInContent: () -> Element?,
        storeSendButton: (Element) -> Void
    ) -> Element? {
        if let cached {
            if isCachedValidInContent(cached) {
                return cached
            }
            clearCached()
        }
        if let container = composerContainer {
            if isContainerValidInContent(container) {
                if let local = findInContainer(container) {
                    storeSendButton(local)
                    return local
                }
            } else {
                clearComposerContainer()
            }
        }
        if let found = findInContent() {
            storeSendButton(found)
            return found
        }
        return nil
    }

    static func resolveModelButton<Element>(
        cached: Element?,
        isCachedValidInContent: (Element) -> Bool,
        clearCached: () -> Void,
        composerContainer: Element?,
        content: Element,
        isContainerValidInContent: (Element) -> Bool,
        clearComposerContainer: () -> Void,
        findExactInRoot: (Element) -> Element?,
        findExactInWindow: () -> Element?,
        findFallbackInRoot: (Element) -> Element?,
        storeModelButton: (Element?) -> Void
    ) -> Element? {
        if let cached {
            if isCachedValidInContent(cached) {
                return cached
            }
            clearCached()
        }
        let searchRoot = resolveComposerContainerRoot(
            cachedContainer: composerContainer,
            content: content,
            isValidInContent: isContainerValidInContent,
            clearContainer: clearComposerContainer
        )
        if let exact = findExactInRoot(searchRoot) ?? findExactInWindow() {
            storeModelButton(exact)
            return exact
        }
        let fallback = findFallbackInRoot(searchRoot)
        storeModelButton(fallback)
        return fallback
    }
}
