/*
 * This file is part of OpenTTD.
 * OpenTTD is free software; you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, version 2.
 * OpenTTD is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
 * See the GNU General Public License for more details. You should have received a copy of the GNU General Public License along with OpenTTD. If not, see <https://www.gnu.org/licenses/old-licenses/gpl-2.0>.
 */

package org.openttd.android;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;
import android.speech.tts.TextToSpeech;
import android.speech.tts.UtteranceProgressListener;
import android.util.Log;

import java.util.ArrayDeque;
import java.util.Locale;

/**
 * Self-voicing: speaks lines through the Android text-to-speech engine.
 *
 * The game calls {@link #speak} from native code, see AndroidSpeak() in
 * src/os/android/android_main.cpp. Every line is written to logcat under the
 * TIQ_TTS tag twice: once when the game asks for it (SPEAK) and once for each
 * callback the engine reports (START, DONE, ERROR). An automated test can
 * therefore tell "the game asked for a line" apart from "the engine spoke it",
 * which is the difference between a screen that is narrated and one that is not.
 */
public final class TiqSpeech {
    private static final String TAG = "TIQ_TTS";

    /** Voices to try, best first; Arabic Egypt is what the game is translated into. */
    private static final Locale[] VOICES = {
        new Locale("ar", "EG"),
        new Locale("ar"),
        Locale.US,
    };

    /** Engine to fall back on when the system has no default text-to-speech engine. */
    private static final String FALLBACK_ENGINE = "com.google.android.tts";

    /** Lines the game wants spoken before the engine finished starting. */
    private static final int MAX_PENDING = 32;

    private static final Handler handler = new Handler(Looper.getMainLooper());
    private static final ArrayDeque<String> pending = new ArrayDeque<>();

    private static TextToSpeech engine;
    private static boolean ready = false;
    private static boolean failed = false;
    private static Locale voice;
    private static int next_id = 0;

    /** The last line handed to the engine, and when, so a redraw cannot repeat it. */
    private static String last_text;
    private static long last_time;

    /** A line repeated inside this window is a redraw, not the player asking again. */
    private static final long REPEAT_WINDOW_MS = 2000;

    private TiqSpeech() {}

    /** Start the speech engine; call once from the activity, on the UI thread. */
    public static void init(final Context context) {
        final Context app = context.getApplicationContext();
        handler.post(() -> {
            if (engine != null || failed) return;
            startEngine(app, null);
        });
    }

    /**
     * Create the engine.
     *
     * @param app The application context.
     * @param engine_package The engine to use, or null for the system default.
     */
    private static void startEngine(final Context app, final String engine_package) {
        final TextToSpeech[] created = new TextToSpeech[1];
        final String name = engine_package == null ? "default" : engine_package;

        TextToSpeech.OnInitListener listener = status -> {
            if (status != TextToSpeech.SUCCESS) {
                Log.e(TAG, "INIT_FAILED engine=" + name + " status=" + status);
                if (created[0] != null) {
                    created[0].shutdown();
                    created[0] = null;
                }
                engine = null;
                /* Some devices ship an engine but leave no default selected; try
                 * that engine by name before giving up on speech. */
                if (engine_package == null) {
                    startEngine(app, FALLBACK_ENGINE);
                } else {
                    failed = true;
                }
                return;
            }

            chooseVoice();
            engine.setOnUtteranceProgressListener(new UtteranceProgressListener() {
                @Override
                public void onStart(String utterance_id) {
                    Log.i(TAG, "START " + utterance_id);
                }

                @Override
                public void onDone(String utterance_id) {
                    Log.i(TAG, "DONE " + utterance_id);
                }

                @Override
                public void onError(String utterance_id) {
                    Log.e(TAG, "ERROR " + utterance_id);
                }
            });
            ready = true;
            Log.i(TAG, "INIT_OK engine=" + name + " voice=" + (voice == null ? "none" : voice.toLanguageTag()));
            while (!pending.isEmpty()) say(pending.poll());
        };

        TextToSpeech new_engine = engine_package == null
                ? new TextToSpeech(app, listener)
                : new TextToSpeech(app, listener, engine_package);
        created[0] = new_engine;
        engine = new_engine;
    }

    /** Pick the best voice the engine actually has, and log what it offered. */
    private static void chooseVoice() {
        for (Locale candidate : VOICES) {
            int available = engine.isLanguageAvailable(candidate);
            Log.i(TAG, "VOICE " + candidate.toLanguageTag() + " available=" + available);
            if (available >= TextToSpeech.LANG_AVAILABLE) {
                voice = candidate;
                engine.setLanguage(candidate);
                return;
            }
        }
    }

    /**
     * Speak a line.
     *
     * Called from the game through OpenTTDActivity.speakLine, on the game thread.
     *
     * @param text What to say.
     * @param interrupt Whether to stop the line that is being spoken first.
     */
    public static void speak(final String text, final boolean interrupt) {
        if (text == null || text.isEmpty()) return;
        handler.post(() -> {
            if (failed) return;
            /* The main menu is announced from ShowSelectGameWindow, which the game
             * calls more than once at startup; without this the same sentence is
             * queued several times and the player hears it again and again. */
            long now = System.currentTimeMillis();
            if (text.equals(last_text) && now - last_time < REPEAT_WINDOW_MS) return;
            last_text = text;
            last_time = now;
            if (!ready) {
                if (pending.size() < MAX_PENDING) pending.add(text);
                return;
            }
            if (interrupt) engine.stop();
            say(text);
        });
    }

    /** Hand one line to the engine, with an id so its callbacks can be matched. */
    private static void say(final String text) {
        if (engine == null) return;
        String utterance_id = "u" + (++next_id);
        Log.i(TAG, "SPEAK " + utterance_id + " " + text);
        engine.speak(text, TextToSpeech.QUEUE_ADD, null, utterance_id);
    }

    /** Stop the engine; call from the activity when it is destroyed. */
    public static void shutdown() {
        handler.post(() -> {
            ready = false;
            pending.clear();
            if (engine != null) {
                engine.stop();
                engine.shutdown();
                engine = null;
            }
        });
    }
}
