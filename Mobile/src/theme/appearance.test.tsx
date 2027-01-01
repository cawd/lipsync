import '../testing/nativeMocks';
import { byId, disposeEngines, portrait, show, styleOf } from '../testing/render';
import { fireEvent, render, screen } from '@testing-library/react-native';
import type { SwarmViewProps } from 'lipsync/contract';
import { createMockBindings } from 'lipsync/mock';
import App from '../App';
import { lightShader } from '../motion/light';
import { palettes } from '.';

let mockSystem = 'light';
jest.mock('react-native/Libraries/Utilities/useColorScheme', () => ({ __esModule: true, default: () => mockSystem }));

beforeEach(() => jest.useFakeTimers());
afterEach(() => { disposeEngines(); jest.useRealTimers(); });

async function launch(system: 'light' | 'dark', capabilities: string[]) {
  mockSystem = system;
  const { engine, bindings } = createMockBindings({ fixture: 'ready', info: { capabilities } });
  const SwarmView = jest.fn((_: SwarmViewProps) => null);
  const view = await render(<App source={{ bindings: { ...bindings, SwarmView } }} metrics={portrait} />);
  const result = { background: styleOf('reading-light').backgroundColor, swarm: SwarmView.mock.calls[0][0] };
  await view.unmount();
  engine.dispose();
  return result;
}

it('follows the system appearance', async () => {
  const light = await launch('light', ['ui.appearance']);
  expect(light.background).toBe(palettes.light.background);
  expect(light.swarm.onLight).toBe(true);
  const dark = await launch('dark', ['ui.appearance']);
  expect(dark.background).toBe(palettes.dark.background);
  expect(dark.swarm).not.toHaveProperty('onLight');
});

it('stays dark on builds locked to dark', async () => {
  const old = await launch('light', ['ui.swarm']);
  expect(old.background).toBe(palettes.dark.background);
  expect(old.swarm).not.toHaveProperty('onLight');
});

it.each(['discovering', 'idle', 'approved', 'denied', 'ready', 'holding', 'locked'])('renders %s in light', async (name) => {
  await show(name, { env: { scheme: 'light' } });
  expect(styleOf('reading-light').backgroundColor).toBe('#FFFFFF');
});

it.each([false, true])('draws the light reading glow (reduce motion: %s)', async (reduceMotion) => {
  await show('locked', { env: { scheme: 'light', reduceMotion } });
  await fireEvent(byId('reading-light'), 'layout', { nativeEvent: { layout: { x: 0, y: 0, width: 402, height: 874 } } });
  for (const node of screen.getAllByTestId('skia-shader', { includeHiddenElements: true })) {
    expect(node.props.shader).toBe(lightShader(palettes.light));
  }
});
