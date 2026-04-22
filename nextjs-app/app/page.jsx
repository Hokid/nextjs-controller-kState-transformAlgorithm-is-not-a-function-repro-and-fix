export default function Home() {
  return (
    <main>
      <h1>TransformStream kState repro</h1>
      <p>
        Hit a dynamic streaming route like <code>/example/foo</code> to exercise
        the Node 22 web streams regression.
      </p>
    </main>
  )
}
