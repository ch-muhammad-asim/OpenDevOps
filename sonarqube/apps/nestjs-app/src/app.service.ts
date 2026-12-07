import { Injectable } from '@nestjs/common';

@Injectable()
export class AppService {
  getHealth(): { service: string; status: string } {
    return { service: 'nestjs-app', status: 'ok' };
  }

  getItems(): { service: string; items: string[] } {
    return { service: 'nestjs-app', items: ['widget-a', 'widget-b'] };
  }
}
