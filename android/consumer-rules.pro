# Flutter registers the plugin by its class name. R8 in a release app
# must keep that class and the methods that Flutter calls.
-keep class ai.oodle.rum.OodleRumPlugin { *; }
