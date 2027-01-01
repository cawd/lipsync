import { registerRootComponent } from 'expo';
import { createElement } from 'react';
import App from './src/App';
import { UpdateBoundary } from './src/updates';

registerRootComponent(() => createElement(UpdateBoundary, null, createElement(App)));
