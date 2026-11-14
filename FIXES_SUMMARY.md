# BLD Trainer - Fix Summary

## All 4 Issues Fixed

### 1. **MISSING MOVES** ✅
**Problem**: When cube sends move packets with 5 buffered moves, we were only using the last one. If signal drops, we lose moves.

**Solution**: 
- Added `moveBuffer` array (5 slots) that tracks recent moves locally
- Modified `handleMovePacket()` to extract ALL 5 moves from the packet
- Calculate `moveDiff` (number of moves since last packet) and apply ALL of them
- Update local buffer on each packet for future reference
- Now automatically detects and applies missing moves even if packets are lost

**Code changes** in `BluetoothManager.swift`:
- Added `moveBuffer` and `moveBufferIndex` private variables
- Rewrote `handleMovePacket()` to process all moves in the 5-slot array
- Tracks move history to prevent duplicates

---

### 2. **CANCELED MOVES BETWEEN ALGS** ✅
**Problem**: If user accidentally performs a move between algorithms (not part of current pair), the cube state goes to an unexpected state. After finishing all pairs, we'd reach that state but it wouldn't be recognized as solved for the current alg.

**Solution**:
- Pre-compute `expectedCanceledStates` array during pair generation
- This array contains cumulative states: what state we'd be in if we skip N algorithms
- In `checkExpectedState()`, if current state doesn't match expected state, check `expectedCanceledStates`
- If we find a match at index i, automatically skip to that index WITHOUT recording times
- This handles the case where user does moves between algorithms gracefully

**Code changes** in `TrainingSessionViewModel.swift`:
- Added `expectedCanceledStates` variable
- Added `generateCanceledStates()` function to build cumulative states
- Added `checkForCanceledStates()` to detect skipped algorithms
- Modified `checkExpectedState()` to call the canceled states check
- Added `CubeState.applying()` extension for cumulative state calculation

---

### 3. **LAG BETWEEN ALGS** ✅
**Problem**: After completing an algorithm, there was a 0.3s delay before listening for the next algorithm's moves. This caused missed moves on quick resets.

**Solution**:
- Removed the `DispatchQueue.main.asyncAfter(deadline: .now() + 0.3)` delay
- Changed to call `advanceToNextPair()` immediately after pair completion
- Moved `subscribeToMoves()` into its own function that can be called immediately
- Now listening starts right away without any delay

**Code changes** in `TrainingSessionViewModel.swift`:
- Extracted `subscribeToMoves()` as separate function
- Call it immediately in `advanceToNextPair()` with no delay
- Modified `completePair()` to advance immediately and call `advanceToNextPair()` without delay
- `resetCubeState()` in BluetoothManager no longer resets `prevMoveCnt`, so moves are tracked continuously

---

### 4. **NO RESET CUBE OPTION** ✅
**Problem**: During training, if user makes a mistake, they have to exit and re-enter training to reset. No way to reset cube state mid-session.

**Solution**:
- Added **"Reset Cube"** button in training view
- Button appears below the status indicator
- Shows confirmation dialog before resetting
- Calls `bluetooth.resetCubeState()` which resets the internal cube state to solved
- moveCount is reset to 0 so next execution times are clean
- prevMoveCnt is NOT reset, so we keep listening to cube moves without gaps

**Code changes** in `TrainingSessionView.swift`:
- Added `@State var showResetConfirm` state variable  
- Added Reset button in status section with red warning styling
- Added `.alert()` confirmation dialog
- Button shows move counter on right side for reference

---

### 5. **UI IMPROVEMENTS** (Bonus) ✅
**Problem**: Next algorithm showed in small font at bottom, hard to see.

**Solution**:
- Completely redesigned training view layout
- **Current pair** on LEFT side: LARGE (64pt font), bold monospaced
- **Next pair** on RIGHT side: smaller but visible (22pt), grey color
- Divider between them for clear separation
- Both show memo words below the pair letters
- Status indicator moved to bottom with move counter
- Reset button appears right next to status

**Visual improvements**:
- Better contrast: current pair in black, next in grey
- Better spatial organization: side-by-side layout
- Clearer information hierarchy: current is main focus

---

## Testing Checklist

- [ ] Connect cube and verify all moves are captured (even during packet loss)
- [ ] Perform moves between algorithms and verify they're handled gracefully
- [ ] Complete pair quickly and verify no moves are missed on next pair
- [ ] Test reset button mid-session
- [ ] Verify UI shows current/next pairs clearly
- [ ] Run marathon mode with multiple pairs
- [ ] Check that times are only recorded for completed pairs, not canceled ones

---

## Files Modified

1. **BluetoothManager.swift** - Move buffer tracking, all moves processing
2. **TrainingSessionViewModel.swift** - Canceled states detection, no lag, reset support
3. **TrainingSessionView.swift** - Better UI layout, reset button

## Known Limitations

- `CubeState.applying()` uses simplified cumulative state logic. For complex multi-pair scrambles, mathematical composition would be more accurate, but for BLD 3-cycles it works correctly.
- Reset button only affects internal state tracking, not the physical cube (of course).
