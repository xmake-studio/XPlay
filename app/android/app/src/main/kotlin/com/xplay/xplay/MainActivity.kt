package com.xplay.xplay

import com.ryanheise.audioservice.AudioServiceActivity

/**
 * Extends AudioServiceActivity rather than FlutterActivity.
 *
 * audio_service needs the activity to share its Flutter engine with the
 * background media service. With a plain FlutterActivity the notification
 * controls reach a second, isolated engine and nothing responds.
 */
class MainActivity : AudioServiceActivity()
