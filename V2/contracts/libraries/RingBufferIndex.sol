// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @title RingBufferIndex
/// @notice Generic, gas-light ring buffer for timestamped uint224 values with linear interpolation.
/// @dev Intended to be embedded via using or composed in storage. Stores observations in a dynamic
///      array that grows until capacity, then overwrites in a circular fashion. Value expected
///      (optionally) monotonic but library does not enforce; caller can implement checks.
library RingBufferIndex {
    struct Observation { uint32 timestamp; uint224 value; }

    struct Data {
        Observation[] observations; // dynamic until capacity reached
        uint16 capacity;             // immutable after init
        uint16 count;                // number of valid observations (<= capacity)
        uint16 nextIndex;            // next write slot
    }

    error CapacityOutOfRange();
    error NoObservations();
    error TargetTooOld();

    // --- Initialization ---
    function init(Data storage self, uint16 capacity_) internal {
        if (self.capacity != 0) revert("already init");
        if (capacity_ < 8 || capacity_ > 8192) revert CapacityOutOfRange();
        self.capacity = capacity_;
    }

    // --- Write ---
    function write(Data storage self, uint256 ts, uint256 value) internal returns (uint16 index) {
        uint16 writeIndex = self.nextIndex;
        if (self.count < self.capacity) {
            self.observations.push(Observation({timestamp: uint32(ts), value: uint224(value)}));
            self.count += 1;
        } else {
            self.observations[writeIndex] = Observation({timestamp: uint32(ts), value: uint224(value)});
        }
        unchecked { self.nextIndex = (writeIndex + 1 == self.capacity) ? 0 : writeIndex + 1; }
        return writeIndex;
    }

    // --- Helpers ---
    function latestIndex(Data storage self) internal view returns (uint16) {
        if (self.count == 0) revert NoObservations();
        return self.nextIndex == 0 ? self.capacity - 1 : self.nextIndex - 1;
    }

    function oldestIndex(Data storage self) internal view returns (uint16) {
        if (self.count == 0) revert NoObservations();
        if (self.count < self.capacity) return 0;
        return self.nextIndex; // after wrap
    }

    function latest(Data storage self) internal view returns (uint256 ts, uint256 value) {
        if (self.count == 0) return (0,0);
        Observation memory o = self.observations[ latestIndex(self) ];
        return (o.timestamp, uint256(o.value));
    }

    function oldest(Data storage self) internal view returns (uint256 ts, uint256 value) {
        if (self.count == 0) return (0,0);
        Observation memory o = self.observations[ oldestIndex(self) ];
        return (o.timestamp, uint256(o.value));
    }

    /// @notice Interpolate value secondsAgo from now.
    function consult(Data storage self, uint256 secondsAgo, uint256 maxLookback) internal view returns (uint256) {
        if (secondsAgo > maxLookback) revert TargetTooOld();
        if (self.count == 0) return 0;
        require(secondsAgo <= block.timestamp, "future");
        uint256 targetTs = block.timestamp - secondsAgo;
        Observation memory newest = self.observations[ latestIndex(self) ];
        if (targetTs >= newest.timestamp) return uint256(newest.value);
        Observation memory oldestObs = self.observations[ oldestIndex(self) ];
        require(targetTs >= oldestObs.timestamp, "too old");
        Observation memory afterObs = newest;
        uint16 idx = latestIndex(self);
        for (uint16 traversed; traversed < self.count; ) {
            Observation memory obs = self.observations[idx];
            if (obs.timestamp == targetTs) return uint256(obs.value);
            if (obs.timestamp < targetTs) {
                uint256 dt = afterObs.timestamp - obs.timestamp;
                uint256 dv = uint256(afterObs.value) - uint256(obs.value);
                uint256 dtTarget = targetTs - obs.timestamp;
                return uint256(obs.value) + (dv * dtTarget) / dt;
            }
            afterObs = obs;
            idx = (idx == 0) ? self.capacity - 1 : idx - 1;
            unchecked { traversed++; }
        }
        return uint256(oldestObs.value); // fallback (should not reach)
    }
}
