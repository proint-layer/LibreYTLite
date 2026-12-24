"""One journey per flag cluster. This is the part that rots as YouTube moves."""
import time
from .actions import (HOME_BTN, SHORTS_BTN, YOU_BTN, CELL, step, tap_name, tap_pred,
                      first_rect, safe_cell_rect, tap_kebab, open_video, sleep_, reset)

def j_feed(s):
    """FEED + TAB BAR + FEED HEADER + launch cold-config. ~26 flags."""
    step(s, "reset to Home", lambda: reset(s))
    step(s, "go Home", lambda: tap_name(s, HOME_BTN, 8))
    step(s, "settle", sleep_(4))
    for i in range(3):
        step(s, "scroll feed %d" % (i + 1), lambda: s.swipe(200, 620, 200, 240, 0.30) is not None)
        step(s, "dwell", sleep_(2))
    step(s, "scroll back up", lambda: s.swipe(200, 300, 200, 660, 0.30) is not None)
    step(s, "visit Subscriptions", lambda: tap_name(s, "id.ui.pivotbar.FEsubscriptions.button", 6))
    step(s, "dwell", sleep_(3))
    step(s, "back Home", lambda: tap_name(s, HOME_BTN, 6))
    step(s, "shot", lambda: (s.shot("feed"), True)[1])

def j_watch(s):
    """PLAYER / WATCH -- the biggest uncovered cluster (36 flags).
    Targets: videoEndTime -> 24hrFormat, redProgressBar, noWatermarks,
    wiFiQualityIndex/autoQuality, noPlayerRemix/Clip/DownloadButton (via the
    scrollable action bar), dontSnapToChapter, noTwoFingerSnapToChapter."""
    step(s, "reset to Home", lambda: reset(s))
    step(s, "open video by URL", lambda: open_video())
    step(s, "play 15s", sleep_(15))
    step(s, "tap player (overlay)", lambda: s.tap(200, 150) is not None)
    step(s, "dwell for end-time tick", sleep_(6))
    step(s, "scroll action bar", lambda: s.swipe(330, 300, 70, 300, 0.35) is not None)
    step(s, "dwell", sleep_(3))
    step(s, "scrub (snap-to-chapter)", lambda: s.swipe(120, 232, 300, 232, 0.5) is not None)
    step(s, "dwell", sleep_(4))
    step(s, "scroll to comments", lambda: s.swipe(200, 620, 200, 300, 0.30) is not None)
    step(s, "dwell", sleep_(4))
    step(s, "shot", lambda: (s.shot("watch"), True)[1])

def j_fullscreen(s):
    """portraitFullscreen / allowedFullScreenOrientations, and the noFeedRotation
    interaction (the two are opposite in spirit -- verify fullscreen still works)."""
    step(s, "open video", lambda: open_video())
    step(s, "dwell", sleep_(10))
    step(s, "tap player", lambda: s.tap(200, 150) is not None)
    step(s, "dwell", sleep_(2))
    step(s, "fullscreen button", lambda: tap_pred(s,
        "label CONTAINS[c] 'full screen' OR label CONTAINS[c] 'fullscreen'", 6))
    step(s, "dwell", sleep_(6))
    step(s, "shot", lambda: (s.shot("fullscreen"), True)[1])
    step(s, "exit fullscreen", lambda: tap_pred(s, "label CONTAINS[c] 'exit full'", 5)
         or s.tap(30, 40) is not None)
    step(s, "dwell", sleep_(3))

def j_pip(s):
    """PIP -- the user-reported bug, and the region the last sweep could not see at all.
    `ytlPipRearm` was read ZERO times previously, so the re-entry fix was never
    exercised. background(N) is the automated equivalent of the home swipe that
    triggers auto-PiP; returning is the 'come back and retry' the fix automates.
    Three cycles because the reported failure is intermittent and shows on re-entry,
    not the first entry."""
    step(s, "reset to Home", lambda: reset(s))
    step(s, "ensure video playing", lambda: open_video())
    step(s, "play 10s", sleep_(10))
    for i in (1, 2, 3):
        step(s, "background 8s (cycle %d)" % i, lambda: s.background(8) is not None)
        step(s, "settle after return", sleep_(5))
        step(s, "shot", lambda: (s.shot("pip_cycle%d" % i), True)[1])

def j_menu(s):
    """MENU (kebab sheet) -- 8 remove*Menu flags, reached from a feed cell's ... button."""
    step(s, "reset to Home", lambda: reset(s))
    step(s, "go Home", lambda: tap_name(s, HOME_BTN, 8))
    step(s, "settle", sleep_(4))
    step(s, "tap kebab", lambda: tap_kebab(s, 10))
    step(s, "dwell for sheet", sleep_(4))
    step(s, "shot", lambda: (s.shot("menu"), True)[1])
    step(s, "dismiss", lambda: s.swipe(200, 700, 200, 860, 0.3) is not None)
    step(s, "dwell", sleep_(2))

def j_share(s):
    """SHARE -- noShareChunk (the si= strip, incl. the _UIConcretePasteboard setters)."""
    step(s, "reset to Home", lambda: reset(s))
    step(s, "open video", lambda: open_video())
    step(s, "dwell", sleep_(8))
    step(s, "tap Share", lambda: tap_pred(s, "label CONTAINS[c] 'share'", 8))
    step(s, "dwell for sheet", sleep_(5))
    step(s, "shot", lambda: (s.shot("share_sheet"), True)[1])
    step(s, "tap Copy link", lambda: tap_pred(s, "label CONTAINS[c] 'copy link'", 6))
    step(s, "dwell", sleep_(3))
    step(s, "shot", lambda: (s.shot("share_after"), True)[1])
    step(s, "dismiss", lambda: tap_pred(s, "label CONTAINS[c] 'close' OR label CONTAINS[c] 'cancel'", 4)
         or s.swipe(200, 700, 200, 860, 0.3) is not None)

def j_shorts(s):
    """SHORTS -- 9 flags incl. shortsProgress, hideShortsActionBar, pinchToFullscreenShorts.
    Needs hideShorts/removeShorts/shortsOnlyMode forced OFF (the `nav` profile)."""
    step(s, "reset to Home", lambda: reset(s))
    step(s, "tap Shorts tab", lambda: tap_name(s, SHORTS_BTN, 10))
    step(s, "dwell", sleep_(9))
    for i in (1, 2):
        step(s, "swipe to next short %d" % i, lambda: s.swipe(200, 640, 200, 180, 0.25) is not None)
        step(s, "dwell", sleep_(7))
    step(s, "shot", lambda: (s.shot("shorts"), True)[1])
    step(s, "leave Shorts", lambda: tap_name(s, HOME_BTN, 6))

def j_queue(s):
    """QUEUE -- enableQueue/queuePaddles, and the nativeQueue spike.

    None of the other journeys ever put anything IN the queue, so every queue hook stayed
    cold and the spike could not fire. This one long-presses a feed cell to raise our
    injected sheet (YouTube's own cell menu is a custom action we cannot invoke -- see
    tap_kebab), takes "Play next", then opens a video so the paddles are on screen.
    """
    step(s, "reset to Home", lambda: reset(s))
    step(s, "settle", sleep_(3))
    for n in range(2):
        def press():
            r = safe_cell_rect(s)
            if not r: return False
            # Centre of the thumbnail, well away from the title row's kebab.
            x = int(r["x"] + r["width"] * 0.5)
            y = int(r["y"] + r["height"] * 0.35)
            s.hold(x, y, 1.0)          # our minimumPressDuration is 0.4
            return "hold(%d,%d)" % (x, y)
        step(s, "long-press cell %d" % (n + 1), press)
        step(s, "dwell for sheet", sleep_(3))
        step(s, "shot", lambda: (s.shot("queue_sheet_%d" % (n + 1)), True)[1])
        step(s, "tap Play next", lambda: tap_pred(s, "label CONTAINS[c] 'play next'", 6))
        step(s, "dwell", sleep_(3))
        # If the sheet is somehow still up, get rid of it before the next pass.
        step(s, "dismiss leftovers", lambda: s.swipe(200, 700, 200, 870, 0.3) is not None)
        step(s, "dwell", sleep_(2))
        # Scroll on so the next long-press lands on a DIFFERENT video. Pressing the same cell
        # twice offers "Remove from queue" instead of "Play next" (the row is deliberately not
        # shown for something already queued), so the second pass found nothing to tap.
        step(s, "scroll to a new cell", lambda: s.swipe(200, 620, 200, 300, 0.3) is not None)
        step(s, "dwell", sleep_(2))
    step(s, "open a video", lambda: open_video())
    step(s, "dwell", sleep_(9))
    step(s, "shot", lambda: (s.shot("queue_player"), True)[1])
    step(s, "tap player (reveal paddles)", lambda: s.tap(200, 180) is not None)
    step(s, "dwell", sleep_(3))
    step(s, "shot", lambda: (s.shot("queue_paddles"), True)[1])
    # The point of the whole journey: -didPressNext: only runs if something actually presses the
    # paddle. Without this the queue hooks stay cold and the log says nothing about them.
    step(s, "press NEXT paddle", lambda: tap_pred(s, "label CONTAINS[c] 'next video' OR label CONTAINS[c] 'next item' OR name CONTAINS[c] 'next'", 6))
    step(s, "dwell", sleep_(8))
    step(s, "shot", lambda: (s.shot("queue_after_next"), True)[1])

    # Second pass, opened the NORMAL way. open_video() uses libreyt://, which lands on a bare
    # singleton -- and a singleton is precisely the case where the paddles ARE ours, so that pass
    # can only ever show the feature working. The reported bug is the other case: tap a feed cell
    # and YouTube often attaches a mix or autoplay playlist, playlistControlsHidden goes NO, and
    # the paddles stay native. Driving only the deep link would keep that invisible forever.
    step(s, "back Home", lambda: reset(s))
    step(s, "queue one more", lambda: (lambda r: (s.hold(int(r["x"] + r["width"] * 0.5),
                                                        int(r["y"] + r["height"] * 0.35), 1.0),
                                                  "held")[1] if r else False)(safe_cell_rect(s)))
    step(s, "dwell for sheet", sleep_(3))
    step(s, "tap Play next", lambda: tap_pred(s, "label CONTAINS[c] 'play next'", 6))
    step(s, "dwell", sleep_(2))
    step(s, "dismiss leftovers", lambda: s.swipe(200, 700, 200, 870, 0.3) is not None)
    step(s, "dwell", sleep_(2))
    step(s, "open a cell by TAPPING it", lambda: (lambda r: (s.tap(int(r["x"] + r["width"] * 0.5),
                                                                   int(r["y"] + r["height"] * 0.35)),
                                                             "tapped")[1] if r else False)(safe_cell_rect(s)))
    step(s, "dwell", sleep_(10))
    step(s, "shot", lambda: (s.shot("queue_tapped_video"), True)[1])
    step(s, "tap player (reveal paddles)", lambda: s.tap(200, 180) is not None)
    step(s, "dwell", sleep_(3))
    step(s, "press NEXT paddle", lambda: tap_pred(s, "label CONTAINS[c] 'next video' OR label CONTAINS[c] 'next item' OR name CONTAINS[c] 'next'", 6))
    step(s, "dwell", sleep_(8))
    step(s, "shot", lambda: (s.shot("queue_after_next_tapped"), True)[1])

    # ---- THIRD PASS: queue while something is ALREADY PLAYING ----------------------------
    #
    # The two passes above both queue from a cold Home, and that turns out to test the one case
    # the feature does not have to get right. With nothing playing there is no now-playing video
    # to seed, so ytlNativeQueueAppend takes its append fallback and logs
    # `nowPlayingIndex=0 is outside a queue of 0` -- correct behaviour (there is nothing to be
    # "next" of) but it means the seed, setNowPlayingIndex: and the
    # nowPlayingIndex+offsetForHeaderItem+1 destination were never once exercised on device, in a
    # journey whose entire purpose is to exercise them. A green run proved nothing about them.
    #
    # So: start a video and NEVER leave the watch page. Queue from the related list below the
    # player, which keeps the player up and gYTLLastActiveVID non-empty. Read the ACCEPTED line
    # after this pass, not the earlier ones -- this is the one that should say
    # `play-next at 1, nowPlaying=0`.
    #
    # An earlier version minimised to the miniplayer and queued from the feed underneath. The
    # add worked, but "restore the player" tapped at a fixed y=800 and landed on a FEED CELL
    # instead of the miniplayer -- so it opened the queued video directly and the paddle press
    # after it measured nothing. The step still reported True, which is the worst kind of green.
    # Staying on the watch page removes the whole class of problem: there is nothing to restore.
    step(s, "back Home again", lambda: reset(s))
    step(s, "open a video to play", lambda: open_video())
    step(s, "let it start", sleep_(10))
    step(s, "shot", lambda: (s.shot("queue_playing_before_add"), True)[1])
    # Scroll the watch page (not the player) down to the related list.
    step(s, "scroll to related", lambda: s.swipe(200, 700, 200, 380, 0.35) is not None)
    step(s, "dwell", sleep_(3))
    step(s, "long-press a related video while playing",
         lambda: (lambda r: (s.hold(int(r["x"] + r["width"] * 0.5),
                                    int(r["y"] + r["height"] * 0.35), 1.0), "held")[1]
                  if r else False)(safe_cell_rect(s)))
    step(s, "dwell for sheet", sleep_(3))
    step(s, "shot", lambda: (s.shot("queue_sheet_playing"), True)[1])
    step(s, "tap Play next (while playing)", lambda: tap_pred(s, "label CONTAINS[c] 'play next'", 6))
    step(s, "dwell", sleep_(4))
    step(s, "shot", lambda: (s.shot("queue_after_add_playing"), True)[1])
    # Back up to the player. A swipe, not a tap at a guessed coordinate.
    step(s, "scroll back to the player", lambda: s.swipe(200, 380, 200, 760, 0.35) is not None)
    step(s, "dwell", sleep_(3))
    step(s, "tap player (reveal paddles)", lambda: s.tap(200, 180) is not None)
    step(s, "dwell", sleep_(3))
    step(s, "shot", lambda: (s.shot("queue_paddles_playing"), True)[1])
    step(s, "press NEXT paddle (should play the queued one)",
         lambda: tap_pred(s, "label CONTAINS[c] 'next video' OR label CONTAINS[c] 'next item' OR name CONTAINS[c] 'next'", 6))
    step(s, "dwell", sleep_(8))
    step(s, "shot", lambda: (s.shot("queue_after_next_playing"), True)[1])

def j_panel(s):
    """NATIVE PANEL -- the FAB and the playlist it opens.

    Written from a device report that listed six symptoms at once, because the manual route to
    them is long and nobody will re-walk it by hand every build. It follows that exact sequence:

      queue with nothing playing -> play one from our sheet -> FAB -> queue again while playing
      -> FAB -> open the panel -> tap a row

    The two orderings matter and are why this is one journey rather than two. Queueing with a
    player up and queueing from a cold feed reach the panel install through different paths
    (insert vs flush-on-latch), and only the second one was broken.

    Judge it by the log, not by step results: every step here can "succeed" while the panel is
    empty. The lines that matter are `panel: engagement panel installed and re-registered`,
    `row: <id> title=…`, and `native-queue: panel renderer rebuilt … playing at N`.
    """
    step(s, "reset to Home", lambda: reset(s))
    step(s, "settle", sleep_(3))

    # --- cold queue: nothing playing ----------------------------------------------------
    for n in range(2):
        step(s, "long-press cell %d (cold)" % (n + 1),
             lambda: (lambda r: (s.hold(int(r["x"] + r["width"] * 0.5),
                                        int(r["y"] + r["height"] * 0.35), 1.0), "held")[1]
                      if r else False)(safe_cell_rect(s)))
        step(s, "dwell for sheet", sleep_(3))
        step(s, "tap Play next", lambda: tap_pred(s, "label CONTAINS[c] 'play next'", 6))
        step(s, "dwell", sleep_(2))
        step(s, "dismiss leftovers", lambda: s.swipe(200, 700, 200, 870, 0.3) is not None)
        step(s, "scroll on", lambda: s.swipe(200, 620, 200, 320, 0.3) is not None)
        step(s, "dwell", sleep_(2))

    # --- play one FROM OUR SHEET: the path where the FAB used to die ---------------------
    # The sheet was dismissed by the loop above, so raise it again before looking for the row.
    # First version tapped straight at "view queue" with no sheet on screen, got False, and then
    # "play the first queued video" tapped a feed cell instead -- a step reporting True while
    # doing something entirely different, which is the worst kind of green.
    step(s, "raise the sheet again",
         lambda: (lambda r: (s.hold(int(r["x"] + r["width"] * 0.5),
                                    int(r["y"] + r["height"] * 0.35), 1.0), "held")[1]
                  if r else False)(safe_cell_rect(s)))
    step(s, "dwell for sheet", sleep_(3))
    step(s, "open the queue sheet", lambda: tap_pred(s, "label CONTAINS[c] 'view queue'", 6))
    step(s, "dwell", sleep_(3))
    step(s, "shot", lambda: (s.shot("panel_queue_sheet"), True)[1])
    # First row of our sheet; it sits below the grabber and title.
    step(s, "play the first queued video", lambda: s.tap(200, 260) is not None)
    step(s, "let the watch page settle", sleep_(10))
    step(s, "shot", lambda: (s.shot("panel_after_sheet_play"), True)[1])
    step(s, "FAB present after sheet-play?",
         lambda: tap_pred(s, "label CONTAINS[c] 'show playlist videos'", 6))
    step(s, "dwell", sleep_(4))
    step(s, "shot", lambda: (s.shot("panel_fab_after_sheet_play"), True)[1])
    step(s, "close panel if open", lambda: tap_pred(s, "label CONTAINS[c] 'close'", 4) or True)
    step(s, "dwell", sleep_(2))

    # --- queue again WHILE playing, then open the panel ----------------------------------
    step(s, "scroll to related", lambda: s.swipe(200, 700, 200, 380, 0.35) is not None)
    step(s, "dwell", sleep_(3))
    step(s, "long-press a related cell (hot)",
         lambda: (lambda r: (s.hold(int(r["x"] + r["width"] * 0.5),
                                    int(r["y"] + r["height"] * 0.35), 1.0), "held")[1]
                  if r else False)(safe_cell_rect(s)))
    step(s, "dwell for sheet", sleep_(3))
    step(s, "tap Play next", lambda: tap_pred(s, "label CONTAINS[c] 'play next'", 6))
    step(s, "dwell", sleep_(4))
    step(s, "back to the player", lambda: s.swipe(200, 380, 200, 760, 0.35) is not None)
    step(s, "dwell", sleep_(3))
    step(s, "tap the FAB", lambda: tap_pred(s, "label CONTAINS[c] 'show playlist videos'", 8))
    # oEmbed has to come back before a row can stop showing its videoID, so give it room.
    step(s, "let titles arrive", sleep_(8))
    step(s, "shot", lambda: (s.shot("panel_open"), True)[1])
    # Tapping a row should play it AND move the highlight. The log line says whether it did.
    step(s, "tap the second row", lambda: s.tap(200, 430) is not None)
    step(s, "dwell", sleep_(9))
    step(s, "shot", lambda: (s.shot("panel_after_row_tap"), True)[1])

def _press_cell(s, label):
    """Long-press whichever feed/related cell is safely on screen."""
    def go():
        r = safe_cell_rect(s)
        if not r: return False
        s.hold(int(r["x"] + r["width"] * 0.5), int(r["y"] + r["height"] * 0.35), 1.0)
        return "held"
    step(s, label, go)
    step(s, "dwell for sheet", sleep_(3))


def j_queuecov(s):
    """QUEUE PATH COVERAGE -- drive every branch the queue can take, on purpose.

    The point is not to look at the screen. It is to make tools/qpathcov.py able to say which of
    the ~24 queue branches were never taken, because every bug in this feature so far lived on a
    path nobody had walked: the flush-on-latch ordering, the frozen panel renderer, the
    stale-cache race, the feed auto-preview seed. A journey that only does the happy path
    re-tests the three branches that already worked.

    Run it against a MODE=flag build under the `user` profile:
        OUT=/tmp/cov ONLY="user:queuecov" LOGLEVEL=4 python3 tools/wdadrive.py run
        python3 tools/qpathcov.py /tmp/cov/ytllog_nav.log

    Each phase below names the markers it is meant to produce, so a missing one points at the
    phase that failed rather than at the feature. Judge this journey by qpathcov's output, NOT by
    its step results -- a step can report True having tapped the wrong thing, which has already
    happened here once.
    """
    # --- A. cold queue: nothing playing, no panel ------------------------------------
    #     expects: append.hold-pending, append.play-next-fallback-append
    step(s, "A: reset to Home", lambda: reset(s))
    step(s, "A: settle", sleep_(3))
    _press_cell(s, "A: long-press a cold cell")
    step(s, "A: Play next (cold)", lambda: tap_pred(s, "label CONTAINS[c] 'play next'", 6))
    step(s, "A: dwell", sleep_(2))
    step(s, "A: dismiss", lambda: s.swipe(200, 700, 200, 870, 0.3) is not None)

    # --- B. queue while the FEED's inline preview is playing --------------------------
    #     expects: append.seed-skipped-preview
    #     The preview starts itself once a cell has been on screen a few seconds, so the dwell
    #     here is load-bearing rather than politeness.
    step(s, "B: scroll to let a preview start", lambda: s.swipe(200, 620, 200, 320, 0.3) is not None)
    step(s, "B: let the preview autoplay", sleep_(8))
    _press_cell(s, "B: long-press during preview")
    step(s, "B: Play next (during preview)", lambda: tap_pred(s, "label CONTAINS[c] 'play next'", 6))
    step(s, "B: dwell", sleep_(2))
    step(s, "B: dismiss", lambda: s.swipe(200, 700, 200, 870, 0.3) is not None)

    # --- C. play a held video from our sheet: the flush path --------------------------
    #     expects: flush.replayed, panel.renderer-rebuilt, panel.pushed, install.ok
    _press_cell(s, "C: long-press for the sheet")
    step(s, "C: open View queue", lambda: tap_pred(s, "label CONTAINS[c] 'view queue'", 6))
    step(s, "C: dwell", sleep_(3))
    step(s, "C: shot", lambda: (s.shot("cov_queue_sheet"), True)[1])
    step(s, "C: play the first row", lambda: s.tap(200, 260) is not None)
    step(s, "C: let the watch page settle", sleep_(12))
    step(s, "C: shot", lambda: (s.shot("cov_after_flush_play"), True)[1])

    # --- D. queue while a real video is playing ---------------------------------------
    #     expects: append.seed-attempt, append.play-next-placed,
    #              append.via-queue-controller, append.accepted, meta.row-updated-in-place
    step(s, "D: scroll to related", lambda: s.swipe(200, 700, 200, 380, 0.35) is not None)
    step(s, "D: dwell", sleep_(3))
    _press_cell(s, "D: long-press a related cell")
    step(s, "D: Play next (hot)", lambda: tap_pred(s, "label CONTAINS[c] 'play next'", 6))
    step(s, "D: let oEmbed answer", sleep_(8))

    # --- E. open the panel and move the highlight -------------------------------------
    #     expects: panel.nowplaying-index-set, and panel.nowplaying-unmatched on some rebuild
    step(s, "E: back to the player", lambda: s.swipe(200, 380, 200, 760, 0.35) is not None)
    step(s, "E: dwell", sleep_(3))
    step(s, "E: tap the FAB", lambda: tap_pred(s, "label CONTAINS[c] 'show playlist videos'", 8))
    step(s, "E: dwell", sleep_(5))
    step(s, "E: shot", lambda: (s.shot("cov_panel_open"), True)[1])
    step(s, "E: tap a row", lambda: s.tap(200, 430) is not None)
    step(s, "E: dwell", sleep_(10))
    step(s, "E: shot", lambda: (s.shot("cov_after_row_tap"), True)[1])

    # --- F. the next paddle with a non-empty queue ------------------------------------
    #     expects: paddle.played-queued, or paddle.stood-down (a DEFENSIVE hit, and a finding)
    step(s, "F: reveal paddles", lambda: s.tap(200, 180) is not None)
    step(s, "F: dwell", sleep_(3))
    step(s, "F: press NEXT",
         lambda: tap_pred(s, "label CONTAINS[c] 'next video' OR label CONTAINS[c] 'next item' OR name CONTAINS[c] 'next'", 6))
    step(s, "F: dwell", sleep_(9))
    step(s, "F: shot", lambda: (s.shot("cov_after_next"), True)[1])

    # --- G. empty the queue, then press next ------------------------------------------
    #     expects: paddle.queue-empty
    step(s, "G: back Home", lambda: reset(s))
    _press_cell(s, "G: long-press for the sheet")
    step(s, "G: open View queue", lambda: tap_pred(s, "label CONTAINS[c] 'view queue'", 6))
    step(s, "G: dwell", sleep_(3))
    step(s, "G: clear the queue", lambda: tap_pred(s, "label CONTAINS[c] 'clear'", 5))
    step(s, "G: dwell", sleep_(3))
    step(s, "G: open a video", lambda: open_video())
    step(s, "G: dwell", sleep_(10))
    step(s, "G: reveal paddles", lambda: s.tap(200, 180) is not None)
    step(s, "G: dwell", sleep_(3))
    step(s, "G: press NEXT on an empty queue",
         lambda: tap_pred(s, "label CONTAINS[c] 'next video' OR label CONTAINS[c] 'next item' OR name CONTAINS[c] 'next'", 6))
    step(s, "G: dwell", sleep_(6))


def j_settings(s):
    """SETTINGS UI -- noHints, plus the five Settings.x KVC sites that were unguarded
    (_orderedCategories, _touchFeedbackController, _switch, _settingsViewControllerDelegate).
    Those run in -layoutSubviews for every cell, so scrolling the list is the point."""
    step(s, "reset to Home", lambda: reset(s))
    step(s, "tap You tab", lambda: tap_name(s, YOU_BTN, 8))
    step(s, "dwell", sleep_(4))
    step(s, "tap Settings", lambda: tap_pred(s, "label CONTAINS[c] 'settings'", 8))
    step(s, "dwell", sleep_(5))
    step(s, "shot", lambda: (s.shot("settings"), True)[1])
    step(s, "open LibreYTLite", lambda: tap_pred(s,
        "label CONTAINS[c] 'ytlite' OR label CONTAINS[c] 'libreyt'", 8))
    step(s, "dwell", sleep_(4))
    for i in range(3):
        step(s, "scroll settings %d" % (i + 1), lambda: s.swipe(200, 620, 200, 260, 0.30) is not None)
        step(s, "dwell", sleep_(2))
    step(s, "shot", lambda: (s.shot("settings_ytlite"), True)[1])
    step(s, "back Home", lambda: tap_name(s, HOME_BTN, 6))

JOURNEYS = {
    "feed": j_feed, "watch": j_watch, "fullscreen": j_fullscreen, "pip": j_pip,
    "menu": j_menu, "share": j_share, "shorts": j_shorts, "settings": j_settings,
    "queue": j_queue,
    "panel": j_panel,
    "queuecov": j_queuecov,
}
