import { mount } from 'svelte';
import Root from './Root.svelte';
import './app.css';
import { installErrorReporting } from './lib/report';

installErrorReporting();
mount(Root, { target: document.getElementById('app')! });
