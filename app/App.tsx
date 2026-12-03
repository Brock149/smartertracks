import React, { useCallback, useEffect, useState } from 'react';
import { View } from 'react-native';
import { NavigationContainer } from '@react-navigation/native';
import { createStackNavigator } from '@react-navigation/stack';
import { StatusBar } from 'expo-status-bar';
import { AuthProvider, useAuth } from './context/AuthContext';
import LoginScreen from './screens/LoginScreen';
import SignupScreen from './screens/SignupScreen';
import ForgotPasswordScreen from './screens/ForgotPasswordScreen';
import AppNavigator from './components/AppNavigator';
import BrandSplash from './components/BrandSplash';
import SuspendedOverlay from './components/SuspendedOverlay';
import ForceUpdateScreen from './screens/ForceUpdateScreen';
import { SafeAreaProvider } from 'react-native-safe-area-context';
import { checkAppVersion, VersionCheckResult } from './utils/versionCheck';

const Stack = createStackNavigator();

function AuthStack() {
  return (
    <Stack.Navigator
      screenOptions={{
        headerShown: false,
      }}
    >
      <Stack.Screen name="Login" component={LoginScreen} />
      <Stack.Screen name="Signup" component={SignupScreen} />
      <Stack.Screen name="ForgotPassword" component={ForgotPasswordScreen} />
    </Stack.Navigator>
  );
}

function AppContent() {
  const { user, loading, suspended } = useAuth();
  const [versionCheck, setVersionCheck] = useState<VersionCheckResult | null>(null);
  const [checkingVersion, setCheckingVersion] = useState(true);
  const [splashDone, setSplashDone] = useState(false);
  const finishSplash = useCallback(() => setSplashDone(true), []);

  useEffect(() => {
    const performVersionCheck = async () => {
      try {
        const result = await checkAppVersion();
        setVersionCheck(result);
      } catch (error) {
        console.error('Version check failed:', error);
      } finally {
        setCheckingVersion(false);
      }
    };

    performVersionCheck();
  }, []);

  const appReady = !loading && !checkingVersion;

  let appTree: React.ReactNode = null;
  if (appReady && versionCheck?.forceUpdate && versionCheck) {
    appTree = (
      <NavigationContainer>
        <StatusBar style="auto" />
        <ForceUpdateScreen
          currentVersion={versionCheck.currentVersion}
          minimumVersion={versionCheck.minimumVersion}
          message={versionCheck.updateMessage}
          storeUrl={versionCheck.storeUrl}
        />
      </NavigationContainer>
    );
  } else if (appReady && user && suspended) {
    appTree = (
      <NavigationContainer>
        <StatusBar style="auto" />
        <SuspendedOverlay />
      </NavigationContainer>
    );
  } else if (appReady) {
    appTree = (
      <NavigationContainer>
        <StatusBar style="auto" />
        {user ? <AppNavigator /> : <AuthStack />}
      </NavigationContainer>
    );
  }

  return (
    <View style={{ flex: 1 }}>
      {appTree}
      {!splashDone && <BrandSplash ready={appReady} onFinish={finishSplash} />}
    </View>
  );
}

export default function App() {
  return (
    <SafeAreaProvider>
      <AuthProvider>
        <AppContent />
      </AuthProvider>
    </SafeAreaProvider>
  );
}
