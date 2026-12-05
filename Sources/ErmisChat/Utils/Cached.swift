//
// Copyright 2025 Ermis Inc.
//

import Foundation
import ErmisShared

/// Works like a lazy variable but can be reset and the value is recomputed.
///
/// This wrapper is useful when you want to expose certain variable which can get computed lazily but you want
/// to cache it for certain period of time to prevent unnecessary recomputing of the value.
@propertyWrapper
class Cached<T> {
    /// When the cached value is reset, this closure is used to lazily get a new value which is then cached again.
    @Atomic var computeValue: (() -> T)!

    var wrappedValue: T {
        if let existing = _cached {
            return existing
        }

        log.assert(computeValue != nil, "You must set the `computeValue` closure before accessing the cached value.")

        // Compute outside `__cached.mutate` so background threads (e.g. `ChannelController.syncQueue`)
        // never hold `Cached`'s recursive lock while calling `viewContext.performAndWait`, avoiding
        // an AB-BA deadlock with `mainContext` merge callbacks calling `Cached.reset()`.
        let computed = computeValue()
        var returnValue: T!
        __cached.mutate { value in
            if let existing = value {
                returnValue = existing
            } else {
                value = computed
                returnValue = computed
            }
        }

        return returnValue
    }

    var projectedValue: (() -> T) {
        get {
            log.assert(computeValue != nil, "You must set the `computeValue` closure before accessing it.")
            return computeValue
        }
        set { computeValue = newValue }
    }

    @Atomic private var _cached: T?

    /// Resets the current cached value. When someone access the `wrappedValue`, the `computeValue` closure is used
    /// to get a new value.
    func reset() {
        _cached = nil
    }
}
