import React, { useEffect, useRef } from 'react';
import { Animated, StyleSheet, Text, View } from 'react-native';
import * as SplashScreen from 'expo-splash-screen';

// Matches the admin intro in BrandIntro.tsx (visibleFor 1357, fade 295).
const MIN_VISIBLE_MS = 1357;
const FADE_MS = 295;

type BrandSplashProps = {
  ready: boolean;
  onFinish: () => void;
};

export default function BrandSplash({ ready, onFinish }: BrandSplashProps) {
  const mountTime = useRef(Date.now());
  const scale = useRef(new Animated.Value(0.82)).current;
  const logoOpacity = useRef(new Animated.Value(0)).current;
  const nameOpacity = useRef(new Animated.Value(0)).current;
  const nameTranslate = useRef(new Animated.Value(12)).current;
  const overlayOpacity = useRef(new Animated.Value(1)).current;
  const hidNativeSplash = useRef(false);

  useEffect(() => {
    const animation = Animated.parallel([
      Animated.timing(logoOpacity, {
        toValue: 1,
        duration: 290,
        useNativeDriver: true,
      }),
      Animated.timing(scale, {
        toValue: 1,
        duration: 730,
        useNativeDriver: true,
      }),
      Animated.sequence([
        Animated.delay(80),
        Animated.parallel([
          Animated.timing(nameOpacity, {
            toValue: 1,
            duration: 280,
            useNativeDriver: true,
          }),
          Animated.timing(nameTranslate, {
            toValue: 0,
            duration: 280,
            useNativeDriver: true,
          }),
        ]),
      ]),
    ]);
    animation.start();
    return () => animation.stop();
  }, [logoOpacity, nameOpacity, nameTranslate, scale]);

  useEffect(() => {
    if (!ready) return;
    let cancelled = false;
    const elapsed = Date.now() - mountTime.current;
    const wait = Math.max(0, MIN_VISIBLE_MS - elapsed);
    const timer = setTimeout(() => {
      if (cancelled) return;
      Animated.timing(overlayOpacity, {
        toValue: 0,
        duration: FADE_MS,
        useNativeDriver: true,
      }).start(({ finished }) => {
        if (finished && !cancelled) onFinish();
      });
    }, wait);
    return () => {
      cancelled = true;
      clearTimeout(timer);
    };
  }, [onFinish, overlayOpacity, ready]);

  const hideNativeSplash = () => {
    if (hidNativeSplash.current) return;
    hidNativeSplash.current = true;
    SplashScreen.hideAsync().catch(() => {});
  };

  return (
    <Animated.View
      style={[styles.overlay, { opacity: overlayOpacity }]}
      onLayout={hideNativeSplash}
      pointerEvents="auto"
    >
      <Animated.Image
        source={require('../assets/adaptive-icon.png')}
        resizeMode="contain"
        style={[styles.logo, { opacity: logoOpacity, transform: [{ scale }] }]}
      />
      <Animated.View
        style={{ opacity: nameOpacity, transform: [{ translateY: nameTranslate }] }}
      >
        <Text style={styles.name}>Smarter Tracks</Text>
      </Animated.View>
    </Animated.View>
  );
}

const styles = StyleSheet.create({
  overlay: {
    ...StyleSheet.absoluteFillObject,
    zIndex: 100,
    backgroundColor: '#ffffff',
    alignItems: 'center',
    justifyContent: 'center',
  },
  logo: {
    width: 168,
    height: 168,
  },
  name: {
    marginTop: 16,
    fontSize: 32,
    fontWeight: '800',
    color: '#1f2937',
    textAlign: 'center',
  },
});
