// Passes microphone samples to the page, with the audio-clock frame they started at.
registerProcessor("recorder", class extends AudioWorkletProcessor {
  process([input]) {
    if (input[0]) this.port.postMessage({ frame: currentFrame, data: input[0].slice() });
    return true;
  }
});
