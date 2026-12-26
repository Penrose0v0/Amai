import { FormPage } from '@/components/form'
import { RemoteHubNotice } from '@/components/remote-hub-notice'
import { MemoryGenerationSection } from './model/generation'
import { ModelProviderForm } from './model/provider-form'

export default function ModelSettings() {
  return (
    <FormPage>
      <RemoteHubNotice />
      <MemoryGenerationSection />
      <ModelProviderForm />
    </FormPage>
  )
}
