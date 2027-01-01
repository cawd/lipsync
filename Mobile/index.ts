// First, so the fatal error handler covers loading the app.
import { UpdateBoundary } from './src/updates';
import { registerRootComponent } from 'expo';
import { createElement } from 'react';
import App from './src/App';

registerRootComponent(() => createElement(UpdateBoundary, null, createElement(App)));
