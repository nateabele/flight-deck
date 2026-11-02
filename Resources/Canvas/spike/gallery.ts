import { createApp, h } from 'vue';
import { MacButton, MacTextField, MacCheckbox, MacSwitch, MacSlider } from '@macvue/core';
import '@macvue/core/style.css';
const sizes = ['mini','small','regular','large'] as const;
createApp({ render: () => h('main', sizes.map(size => h('section', { 'data-size': size }, [
  h('h2', size), ...[false,true].flatMap(disabled => [
    h(MacButton, { size, disabled }, () => 'Save'),
    h(MacTextField, { size, disabled, modelValue: 'Text' }),
    h(MacCheckbox, { size, disabled, modelValue: true }, () => 'Enabled'),
    h(MacSwitch, { size, disabled, modelValue: true }),
    h(MacSlider, { size, disabled, modelValue: 50 })
  ])
]))) }).mount('#gallery');
