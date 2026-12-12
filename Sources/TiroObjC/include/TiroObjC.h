#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Führt `block` aus und fängt Objective-C-Exceptions ab (Swift kann das nicht).
/// AVAudioEngine wirft z. B. bei `installTap` mit Formatkonflikt (Gerät im Umbau) eine
/// NSException statt eines Fehlers – ungefangen beendet das die App mitten in der Aufnahme.
/// Liefert NO und setzt `error`, wenn eine Exception auftrat.
BOOL TiroCatchException(NS_NOESCAPE void (^block)(void), NSError * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
